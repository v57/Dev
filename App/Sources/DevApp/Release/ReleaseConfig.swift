//
//  ReleaseConfig.swift
//  Dev
//

import Foundation

// MARK: - ReleaseConfig

/// A project's `release.env`: how `release.sh` builds and ships it. The file is the
/// source of truth, so a release from Dev and one from a terminal are the same.
/// Keys Dev does not know are kept as they are.
nonisolated struct ReleaseConfig: Equatable, Sendable {
  static let fileName = "release.env"

  var values: [String: String] = [:]
  /// Lines Dev does not model (other keys, comments), written back unchanged.
  var extraLines: [String] = []
  /// The App Store Connect values as `load` found them, so `save` writes the machine-wide file only when they change.
  private var loadedAppStoreConnect: [String: String] = [:]

  /// The keys the Release tool edits, in file order, with the line written above each.
  static let fields: [(key: String, comment: String?)] = [
    ("APP_NAME", "How Tools/release/release.sh ships this app (see release.env.example)."),
    ("SCHEME", nil), ("PROJECT", nil), ("WORKSPACE", nil), ("PLATFORM", nil), ("TEAM_ID", nil), ("VERSION", nil),
    ("TEST_SCHEME", ""), ("TEST_DESTINATION", nil), ("SCREENSHOT_TEST", nil),
    ("SCREENSHOT_LOCALES", nil), ("SCREENSHOT_DESTINATION", nil),
    ("DIRECT_DOWNLOAD", ""), ("DIRECT_ARCHS", nil), ("DIRECT_SETTINGS", nil), ("NOTARY_PROFILE", nil),
    ("GITHUB_REPO", ""), ("GITHUB_DRAFT", nil),
    ("APP_STORE", ""),
  ]

  /// The tag of this version's GitHub release when it isn't `v<version>`, written under GITHUB_DRAFT only when set.
  static let githubTagField = "GITHUB_TAG"

  /// The App Store's own version, platform and scheme, written under APP_STORE only when set: an app on GitHub for the
  /// Mac at 0.1.0 can ship 1.0 for iPhone and iPad through the App Store, from an iOS target of its own.
  static let appStoreFields: [String] = ["APP_STORE_VERSION", "APP_STORE_PLATFORM", "APP_STORE_SCHEME"]

  /// The platform App Store Connect gets this app for (`macos`, `ios`, `tvos` or `visionos`): APP_STORE_PLATFORM,
  /// else PLATFORM, else macOS. Store Text and the screenshot upload write to that platform's version.
  var appStorePlatform: String {
    let platform = self["APP_STORE_PLATFORM"].isEmpty ? self["PLATFORM"] : self["APP_STORE_PLATFORM"]
    return ["ios", "tvos", "visionos"].contains(platform) ? platform : "macos"
  }

  /// The other platforms' and stores' keys, written only when set (most apps ship on Apple platforms only).
  static let platformFields: [String] = [
    "PACKAGE_PATH", "SWIFTUI_PATH", "WINDOWS_ARCHS", "WINDOWS_PRODUCT", "WINDOWS_HOST", "LINUX_PRODUCT", "LINUX_HOST",
    "LINUX_STATIC", "LINUX_JOBS", "LINUX_CATEGORIES", "ANDROID_PRODUCT", "ANDROID_KEYSTORE", "ANDROID_KEY_ALIAS",
    "ANDROID_KEYCHAIN_ITEM", "GOOGLE_PLAY", "GOOGLE_PLAY_TRACK", "GOOGLE_PLAY_KEY_PATH", "GOOGLE_PLAY_PACKAGE",
    "MS_STORE", "MS_STORE_APP_ID", "MS_STORE_TENANT_ID", "MS_STORE_CLIENT_ID",
  ]

  /// An empty value and a missing key mean the same to the script, so only
  /// non-empty values are held.
  subscript(key: String) -> String {
    get { values[key] ?? "" }
    set { values[key] = newValue.isEmpty ? nil : newValue }
  }

  // MARK: - file

  static func url(in root: URL) -> URL { root.appendingPathComponent(fileName) }

  /// The project's release.env, with the App Store Connect key's IDs from the machine-wide file
  /// (`AppStoreConnectKey.machineFile`). ASC_* values still in an old release.env are kept only where that file has
  /// none, and move there on the next `save`.
  static func load(from root: URL) -> ReleaseConfig? {
    guard let text = try? String(contentsOf: url(in: root), encoding: .utf8) else { return nil }
    var config = parse(text)
    let machine = AppStoreConnectKey.loadMachineValues()
    for key in AppStoreConnectKey.keys {
      if let value = machine[key], !value.isEmpty { config[key] = value }
    }
    config.loadedAppStoreConnect = machine
    return config
  }

  static func parse(_ text: String) -> ReleaseConfig {
    var config = ReleaseConfig()
    let known = Set(fields.map(\.key) + [githubTagField] + appStoreFields + platformFields + AppStoreConnectKey.keys)
    for raw in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty, !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else {
        // Dev writes its own comments; only foreign ones are kept.
        if line.hasPrefix("#"), line != "# " + platformComment,
           !fields.contains(where: { $0.comment.map { "# " + $0 } == line }) {
          config.extraLines.append(raw)
        }
        continue
      }
      let key = String(line[..<equals])
      guard known.contains(key) else {
        config.extraLines.append(raw)
        continue
      }
      config[key] = value(String(line[line.index(after: equals)...]))
    }
    return config
  }

  /// A shell value: quoted, or bare up to an unquoted comment.
  private static func value(_ text: String) -> String {
    let text = text.trimmingCharacters(in: .whitespaces)
    if let quote = text.first, quote == "\"" || quote == "'" {
      let body = text.dropFirst()
      return String(body.prefix { $0 != quote })
    }
    if let hash = text.range(of: " #") { return String(text[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
    return text
  }

  func rendered() -> String {
    var lines: [String] = []
    for (key, comment) in Self.fields {
      if let comment { lines.append(comment.isEmpty ? "" : "# " + comment) }
      let value = self[key]
      let needsQuotes = value.contains { $0 == " " || $0 == "#" || $0 == "\"" || $0 == "$" }
      lines.append("\(key)=" + (needsQuotes ? "'\(value)'" : value))
      if key == "GITHUB_DRAFT", !self[Self.githubTagField].isEmpty {
        lines.append("\(Self.githubTagField)=\(self[Self.githubTagField])")
      }
      if key == "APP_STORE" {
        for store in Self.appStoreFields where !self[store].isEmpty { lines.append("\(store)=\(self[store])") }
      }
    }
    let platforms = Self.platformFields.filter { !self[$0].isEmpty }
    if !platforms.isEmpty {
      lines += ["", "# " + Self.platformComment]
      for key in platforms {
        let value = self[key]
        let needsQuotes = value.contains { $0 == " " || $0 == "#" || $0 == "\"" || $0 == "$" }
        lines.append("\(key)=" + (needsQuotes ? "'\(value)'" : value))
      }
    }
    if !extraLines.isEmpty { lines.append(""); lines += extraLines }
    return lines.joined(separator: "\n") + "\n"
  }

  static let platformComment = "Windows and Linux (built on a VM), Android, and their stores."

  /// Writes release.env, which never holds the App Store Connect key's IDs (a tracked release.env is public, and
  /// release.sh refuses one that does), and the machine-wide file when those changed.
  func save(to root: URL) throws {
    try rendered().write(to: Self.url(in: root), atomically: true, encoding: .utf8)
    let asc = Dictionary(uniqueKeysWithValues: AppStoreConnectKey.keys.map { ($0, self[$0]) })
    let before = Dictionary(uniqueKeysWithValues: AppStoreConnectKey.keys.map { ($0, loadedAppStoreConnect[$0] ?? "") })
    if asc != before { try AppStoreConnectKey.saveMachineValues(asc) }
  }

  // MARK: - first setup

  /// A starting config read from the project itself: its Xcode project, first
  /// scheme, team, platform and GitHub remote.
  static func detect(in root: URL) async -> ReleaseConfig {
    var config = ReleaseConfig()
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    let workspace = names.first { $0.hasSuffix(".xcworkspace") }
    let project = names.first { $0.hasSuffix(".xcodeproj") }
    var container: [String] = []
    if let workspace {
      config["WORKSPACE"] = workspace
      container = ["-workspace", workspace]
    } else if let project {
      config["PROJECT"] = project
      container = ["-project", project]
    }
    let list = await LineProcess.run("/usr/bin/xcodebuild", container + ["-list", "-json"], directory: root)
    if let data = list.output.data(using: .utf8).flatMap(jsonObject),
       let schemes = ((data["project"] ?? data["workspace"]) as? [String: Any])?["schemes"] as? [String] {
      let preferred = project.map { ($0 as NSString).deletingPathExtension } ?? ""
      config["SCHEME"] = schemes.first { $0 == preferred } ?? schemes.first ?? ""
    }
    config["APP_NAME"] = config["SCHEME"]
    if !config["SCHEME"].isEmpty {
      let settings = await LineProcess.run(
        "/usr/bin/xcodebuild", container + ["-scheme", config["SCHEME"], "-showBuildSettings"], directory: root)
      let value = { (name: String) in
        settings.output.split(separator: "\n")
          .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(name + " = ") }
          .map { String($0.split(separator: "=", maxSplits: 1)[1]).trimmingCharacters(in: .whitespaces) } ?? ""
      }
      config["TEAM_ID"] = value("DEVELOPMENT_TEAM")
      config["PLATFORM"] = value("PLATFORM_NAME") == "macosx" ? "macos" : "ios"
      if !value("PRODUCT_NAME").isEmpty { config["APP_NAME"] = value("PRODUCT_NAME") }
    }
    config["DIRECT_DOWNLOAD"] = config["PLATFORM"] == "macos" ? "zip dmg" : ""
    config["DIRECT_ARCHS"] = config["PLATFORM"] == "macos" ? "universal" : ""
    config["SCREENSHOT_LOCALES"] = "en-US"
    config["GITHUB_DRAFT"] = "yes"
    config["APP_STORE"] = config["PLATFORM"] == "ios" ? "yes" : "no"
    let remote = await LineProcess.run("/usr/bin/git", ["remote", "get-url", "origin"], directory: root)
    config["GITHUB_REPO"] = githubRepo(from: remote.output)
    let machine = AppStoreConnectKey.loadMachineValues()
    for (key, value) in machine { config[key] = value }
    config.loadedAppStoreConnect = machine
    return config
  }

  /// `owner/repo` from a GitHub remote URL, or "".
  static func githubRepo(from remote: String) -> String {
    let remote = remote.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let range = remote.range(of: "github.com[:/]", options: .regularExpression) else { return "" }
    var path = String(remote[range.upperBound...])
    if path.hasSuffix(".git") { path.removeLast(4) }
    return path.split(separator: "/").count == 2 ? path : ""
  }

  private static func jsonObject(_ data: Data) -> [String: Any]? {
    // xcodebuild may print warnings before the JSON.
    guard let start = data.firstIndex(of: UInt8(ascii: "{")) else { return nil }
    return try? JSONSerialization.jsonObject(with: data[start...]) as? [String: Any]
  }
}
