//
//  ScreenshotProcessor.swift
//  Dev
//

import DevGraphics
import DevScreenshots
import DevScreenshotsCapture
import Foundation
import PlatformImage

// MARK: - Library

/// The screenshots a project has on disk: what `dev-screenshots` captured for the scenes in `.dev/screenshots.json`
/// (`<output>/manifest.json`, `.build/screenshots/` by default) and what `framing` made of them
/// (`<output>/framed/`), with each scene's status against the current commit.
nonisolated struct ScreenshotLibrary: Sendable {
  struct Shot: Identifiable, Hashable, Sendable {
    /// The scene's id.
    let name: String
    let locale: String
    let platform: ScreenshotConfig.Platform
    /// The simulator's name; nil on the Mac.
    let device: String?
    let appearance: ScreenshotConfig.Appearance
    /// The manifest's path, relative to the output folder (`mac/en-US/01-history.png`).
    let file: String
    let captured: URL
    /// The framed picture, when it was rendered after this capture.
    let final: URL?
    let pixelWidth: Int
    let pixelHeight: Int
    /// The framed picture's size: the framing's.
    let framedWidth: Int
    let framedHeight: Int
    let taken: ScreenshotManifest.Taken
    /// The scene's state against the current commit and config.
    let state: ScreenshotStatus.State

    var id: String { file }
    var target: String { device ?? "Mac" }
    var needsCapture: Bool { !state.isCurrent }
    var title: String { appearance == .dark ? "\(name) (Dark)" : name }

    /// The picture to show and its pixel size.
    func picture(framed: Bool) -> (url: URL, width: Int, height: Int) {
      if framed, let final { return (final, framedWidth, framedHeight) }
      return (captured, pixelWidth, pixelHeight)
    }
  }

  let root: URL
  /// nil when the project has no `.dev/screenshots.json`.
  let config: ScreenshotConfig?
  /// Why the file didn't parse.
  let configError: String?
  let status: ScreenshotStatus?
  let locales: [String]
  /// "Mac" and the simulators' names, in the config's order.
  let targets: [String]
  let shots: [Shot]

  var capturedAt: Date? { shots.map(\.taken.date).max() }
  var build: Int? { shots.compactMap(\.taken.build).max() }
  /// The scenes the commits or the config have moved past since their pictures.
  var outdated: [ScreenshotStatus.Scene] { status?.scenes.filter { !$0.state.isCurrent } ?? [] }

  func shots(in locale: String, on target: String? = nil) -> [Shot] {
    shots.filter { $0.locale == locale && (target == nil || $0.target == target) }
  }

  /// The pictures App Store Connect gets for a platform (`macos` or `ios`), per locale: the framed ones of the first
  /// appearance, the Mac's for macOS, and for iOS the first iPhone's, the first iPad's and the first iPhone Duo's
  /// (one display type each), in the scenes' order.
  /// `kinds` narrows it to some of them (`[.duo]`).
  func uploadFiles(platform: String = "macos", kinds only: [ScreenshotConfig.Platform] = []) -> [String: [URL]] {
    let appearance = config?.appearances.first ?? .light
    let framed = shots.filter { $0.final != nil && $0.appearance == appearance }
    let kinds = (platform == "ios" ? [.iphone, .ipad, .duo] : platform == "macos" ? [.mac] : [ScreenshotConfig.Platform]())
      .filter { only.isEmpty || only.contains($0) }
    // One device per kind: a second iPhone of the same display type would replace the first one's pictures.
    let targets = kinds.compactMap { kind in framed.first { $0.platform == kind }?.target }
    // App Store Connect takes at most `appStoreLimit` pictures per display type: the first ones, in scene order.
    return Dictionary(grouping: framed.filter { targets.contains($0.target) }, by: \.locale)
      .mapValues { shots in
        targets.flatMap { target in shots.filter { $0.target == target }.prefix(Self.appStoreLimit) }.compactMap(\.final)
      }
  }

  /// The most screenshots App Store Connect keeps for one display type and locale.
  static let appStoreLimit = 10

  /// Reads what is on disk now: the config, the manifest and git, so off the main actor.
  static func scan(_ root: URL) -> ScreenshotLibrary {
    let config: ScreenshotConfig?
    var configError: String?
    do {
      config = try ScreenshotConfig.load(in: root)
    } catch {
      config = nil
      configError = "\(ScreenshotConfig.path) doesn't read: \(error.localizedDescription)"
    }
    guard let config else {
      return ScreenshotLibrary(
        root: root, config: nil, configError: configError, status: nil, locales: [], targets: [], shots: [])
    }
    let fm = FileManager.default
    let output = config.outputURL(in: root)
    let manifest = ScreenshotManifest.load(in: output) ?? ScreenshotManifest()
    let status = ScreenshotStatus.check(config: config, manifest: manifest, root: root)
    let states = Dictionary(status.scenes.map { ($0.id, $0.state) }) { first, _ in first }
    let order = Dictionary(config.scenes.enumerated().map { ($1.id, $0) }) { first, _ in first }

    var shots: [Shot] = []
    // The manifest's pictures of the config's scenes, in its order; removed scenes and deleted files drop out.
    for shot in manifest.shots where order[shot.scene] != nil {
      let captured = output.appendingPathComponent(shot.file)
      guard fm.fileExists(atPath: captured.path) else { continue }
      let framed = config.framedURL(of: shot.file, in: root)
      let rendered = modified(framed).map { $0 >= (modified(captured) ?? .distantPast) } ?? false
      let framing = config.framing(for: shot.platform).oriented(
        platform: shot.platform, width: shot.width, height: shot.height)
      shots.append(Shot(
        name: shot.scene, locale: shot.locale, platform: shot.platform, device: shot.device,
        appearance: shot.appearance, file: shot.file, captured: captured, final: rendered ? framed : nil,
        pixelWidth: shot.width, pixelHeight: shot.height, framedWidth: framing.width,
        framedHeight: framing.height, taken: shot.taken, state: states[shot.scene] ?? .missing))
    }
    let targetOrder = ["Mac"] + (config.ios?.devices ?? [])
    func rank<T: Equatable>(_ value: T, in list: [T]) -> Int { list.firstIndex(of: value) ?? list.count }
    shots.sort {
      ($0.locale, rank($0.target, in: targetOrder), order[$0.name] ?? 0, $0.appearance == .dark ? 1 : 0)
        < ($1.locale, rank($1.target, in: targetOrder), order[$1.name] ?? 0, $1.appearance == .dark ? 1 : 0)
    }
    let present = Set(shots.map(\.locale))
    // The config's locales first, in its order (the development language leads), then any older ones.
    let locales = config.locales.filter(present.contains) + present.subtracting(config.locales).sorted()
    let targets = targetOrder.filter { target in shots.contains { $0.target == target } }
    return ScreenshotLibrary(
      root: root, config: config, configError: nil, status: status, locales: locales, targets: targets, shots: shots)
  }

  static func pixelSize(_ url: URL) -> (Int, Int) {
    ImageFile.pixelSize(at: url) ?? (0, 0)
  }

  private static func modified(_ url: URL) -> Date? {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
  }
}

extension ScreenshotStatus.State {
  /// Why the scene needs a new capture, for a tooltip; nil when it doesn't.
  var reason: String? {
    switch self {
    case .current: nil
    case .missing: String(localized: "Not captured yet")
    case .incomplete(let missing): String(localized: "\(missing) of its pictures are missing")
    case .changed: String(localized: "Its arguments or the capture settings changed since")
    case .outdated(let commits?): String(localized: "\(commits) commits since its capture")
    case .outdated(nil): String(localized: "Taken at a commit that is gone")
    }
  }
}

// MARK: - Processor

/// Renders the App Store pictures with the config's `framing`: the background, the scene's caption translated on top,
/// the capture scaled with rounded corners and a shadow. Pure Core Graphics, so it runs off the main actor and in the
/// MCP server alike.
nonisolated enum ScreenshotProcessor {
  struct Report: Sendable {
    var succeeded = true
    var lines: [String] = []
    /// Captions that need more lines than the framing allows: the pictures' manifest paths.
    var overflowing: [String] = []
    var rendered = 0
  }

  /// Frames the latest captures. Without a `framing` section it frames with a starter one, without writing it.
  static func processLatest(in root: URL) async -> Report {
    await Task.detached(priority: .userInitiated) { process(root) }.value
  }

  static func process(_ root: URL) -> Report {
    var report = Report()
    let library = ScreenshotLibrary.scan(root)
    guard let config = library.config else {
      report.succeeded = false
      report.lines.append(library.configError ?? "No \(ScreenshotConfig.path): describe the scenes there first.")
      return report
    }
    let platforms = config.framedPlatforms
    guard !platforms.isEmpty else {
      report.succeeded = false
      report.lines.append("The config captures on no platform to frame.")
      return report
    }
    // Every captured platform at its own size: the App Store wants the iPhone's and the iPad's alike.
    let captions = Dictionary(config.scenes.map { ($0.id, $0.caption) }) { first, _ in first }
    var sizes: [String] = []
    for platform in platforms {
      let shots = library.shots.filter { $0.platform == platform }
      guard !shots.isEmpty else { continue }
      let platformFraming = config.framing(for: platform)
      let catalog = CaptionCatalog.load(root.appendingPathComponent(platformFraming.caption.catalog))
      var framings: [String] = []
      for shot in shots {
        // An iPhone Duo's pictures are landscape unfolded and portrait closed: each at its posture's size.
        let framing = platformFraming.oriented(platform: platform, width: shot.pixelWidth, height: shot.pixelHeight)
        let size = "\(framing.width) × \(framing.height)"
        if !framings.contains(size) { framings.append(size) }
        let caption = (captions[shot.name] ?? nil).map { CaptionCatalog.caption($0, locale: shot.locale, in: catalog) }
        do {
          let lines = try ScreenshotFramer.render(
            shot.captured, caption: caption, background: framing.background(of: shot.name), framing: framing,
            to: config.framedURL(of: shot.file, in: root))
          if lines > framing.caption.maxLines { report.overflowing.append(shot.file) }
          report.rendered += 1
        } catch {
          report.succeeded = false
          report.lines.append("\(shot.file): \(error.localizedDescription)")
        }
      }
      sizes += framings
    }
    guard !sizes.isEmpty else {
      report.succeeded = false
      report.lines.append("No captured screenshots: capture first.")
      return report
    }
    report.lines.append(
      "Rendered \(report.rendered) pictures at \(sizes.joined(separator: ", ")) into "
        + "\(config.output)/\(ScreenshotConfig.Framing.folder)")
    for item in report.overflowing { report.lines.append("Caption too long: \(item)") }
    saveReport(report, in: config.framedURL(of: "", in: root))
    return report
  }

  // MARK: - report

  /// The last framing's findings, read by the Screenshots tab's checks.
  struct SavedReport: Codable, Sendable {
    var date: Date
    var rendered: Int
    var overflowing: [String]
    var errors: [String]
  }

  private static func saveReport(_ report: Report, in folder: URL) {
    let saved = SavedReport(date: Date(), rendered: report.rendered, overflowing: report.overflowing,
                            errors: report.succeeded ? [] : report.lines)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? encoder.encode(saved).write(to: folder.appendingPathComponent("report.json"), options: .atomic)
  }

  static func loadReport(in root: URL) -> SavedReport? {
    guard let config = try? ScreenshotConfig.load(in: root),
          let data = try? Data(contentsOf: config.framedURL(of: "report.json", in: root))
    else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(SavedReport.self, from: data)
  }
}
