//
//  AppStoreConnect.swift
//  Dev
//

import ComponentKit
import CryptoKit
import Foundation
import SwiftUI

// MARK: - API

/// The slice of the App Store Connect API Dev needs, signed with the API key
/// release.env already names (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH): find the
/// app and its editable version, replace each locale's screenshots of one display
/// type (below), and read and write its text (`StoreAppStoreConnect.swift`).
nonisolated struct AppStoreConnectAPI: Sendable {
  let keyID: String
  let issuerID: String
  let privateKey: P256.Signing.PrivateKey
  /// How requests go out: URLSession, or a stub in tests.
  var send: StoreHTTP.Send = StoreHTTP.live

  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  init(keyID: String, issuerID: String, privateKey: P256.Signing.PrivateKey, send: @escaping StoreHTTP.Send) {
    self.keyID = keyID
    self.issuerID = issuerID
    self.privateKey = privateKey
    self.send = send
  }

  init(config: ReleaseConfig) throws {
    let keyID = config["ASC_KEY_ID"], issuer = config["ASC_ISSUER_ID"]
    var path = config["ASC_KEY_PATH"]
    guard !keyID.isEmpty, !path.isEmpty else {
      throw Failure(message: "Add an App Store Connect API key in Release Settings (a key file and its key ID).")
    }
    if path.hasPrefix("~") { path = NSHomeDirectory() + path.dropFirst() }
    guard let pem = try? String(contentsOfFile: path, encoding: .utf8) else {
      throw Failure(message: "Cannot read the API key at \(path).")
    }
    self.keyID = keyID
    self.issuerID = issuer
    self.privateKey = try Self.privateKey(pem: pem)
  }

  /// The key in a `.p8` file (PKCS #8 PEM, as App Store Connect downloads it).
  static func privateKey(pem: String) throws -> P256.Signing.PrivateKey {
    do {
      return try P256.Signing.PrivateKey(pemRepresentation: pem)
    } catch {
      throw Failure(message: "Not an App Store Connect API key: expected a P-256 private key in PEM form.")
    }
  }

  /// A 15-minute ES256 token.
  private func token() throws -> String {
    func base64URL(_ data: Data) -> String {
      data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID, "typ": "JWT"])
    let now = Int(Date().timeIntervalSince1970)
    // A team key names its issuer; an individual key has none and signs as the user.
    var payload: [String: Any] = ["iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"]
    if issuerID.isEmpty { payload["sub"] = "user" } else { payload["iss"] = issuerID }
    let claims = try JSONSerialization.data(withJSONObject: payload)
    let signingInput = base64URL(header) + "." + base64URL(claims)
    let signature = try privateKey.signature(for: Data(signingInput.utf8))
    return signingInput + "." + base64URL(signature.rawRepresentation)
  }

  func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
    guard let url = URL(string: path.hasPrefix("http") ? path : "https://api.appstoreconnect.apple.com" + path) else {
      throw Failure(message: "Bad URL \(path)")
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer \(try token())", forHTTPHeaderField: "Authorization")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, status) = try await send(request)
    let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    guard (200..<300).contains(status) else {
      let detail = ((json["errors"] as? [[String: Any]])?.first?["detail"] as? String) ?? "HTTP \(status)"
      throw Failure(message: "\(method) \(path): \(detail)")
    }
    return json
  }

  static func data(_ json: [String: Any]) -> [[String: Any]] {
    if let list = json["data"] as? [[String: Any]] { return list }
    if let one = json["data"] as? [String: Any] { return [one] }
    return []
  }

  static func attribute(_ item: [String: Any], _ key: String) -> Any? {
    (item["attributes"] as? [String: Any])?[key]
  }

  /// The app information that takes changes: one in preparation or sent back, then any other that isn't live or
  /// replaced, then the first. An app with a version waiting for release (Hub's visionOS 1.0 while 1.1 was prepared)
  /// has an app information of its own that refuses changes, and it can come before the one being prepared.
  static func editableAppInfo(_ infos: [[String: Any]]) -> [String: Any]? {
    func state(_ item: [String: Any]) -> String {
      attribute(item, "state") as? String ?? attribute(item, "appStoreState") as? String ?? ""
    }
    let editable = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "READY_FOR_REVIEW"]
    let closed = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_INFO", "PENDING_RELEASE",
                  "PENDING_DEVELOPER_RELEASE", "ACCEPTED", "IN_REVIEW", "WAITING_FOR_REVIEW"]
    return infos.first { editable.contains(state($0)) }
      ?? infos.first { !closed.contains(state($0)) }
      ?? infos.first
  }

  /// App Store Connect's display type for a picture of this size.
  static func displayType(width: Int, height: Int, platform: String) -> String {
    if platform == "macos" { return "APP_DESKTOP" }
    if platform == "tvos" { return "APP_APPLE_TV" }
    if platform == "visionos" { return "APP_APPLE_VISION_PRO" }
    let long = max(width, height)
    switch long {
    case 2868, 2796, 2622, 2556: return "APP_IPHONE_67"
    case 2688, 2778: return "APP_IPHONE_65"
    case 2752, 2732: return "APP_IPAD_PRO_3GEN_129"
    // The iPhone Duo: unfolded 2853 × 2007, closed 1398 × 2034, either way round.
    case 2853, 2034: return "APP_IPHONE_DUO"
    default: return "APP_IPHONE_67"
    }
  }

  /// The device a display type is for (`iphone`, `ipad`, `duo`), whose sets App Store Connect shows in one place:
  /// the largest one's pictures scaled down where a smaller display has none of its own.
  static func displayFamily(_ type: String) -> String {
    let name = type.replacingOccurrences(of: "IMESSAGE_", with: "")
    if name == "APP_IPHONE_DUO" { return "duo" }
    if name.hasPrefix("APP_IPHONE_") { return "iphone" }
    if name.hasPrefix("APP_IPAD_") { return "ipad" }
    return name
  }

  // MARK: Upload

  /// Replaces the screenshots of `displayType` in every locale of the app's
  /// editable version with the files given, in order. Reports progress lines.
  func uploadScreenshots(
    bundleID: String, platform: String, files: [String: [URL]], replaceExisting: Bool,
    progress: @Sendable (String) -> Void
  ) async throws {
    let appID = try await appID(bundleID: bundleID)
    let ascPlatform = Self.ascPlatform(platform)
    let versions = Self.data(try await request(
      "GET", "/v1/apps/\(appID)/appStoreVersions?filter[platform]=\(ascPlatform)&limit=20"))
    guard let version = versions.first(where: { Self.editableStates.contains(Self.state(of: $0)) }), let versionID = version["id"] as? String else {
      throw Failure(message: "The app has no version in Prepare for Submission. Create one in App Store Connect first.")
    }
    progress("Version \(Self.attribute(version, "versionString") as? String ?? "")")
    let localizations = Self.data(try await request(
      "GET", "/v1/appStoreVersions/\(versionID)/appStoreVersionLocalizations?limit=50"))
    for (locale, urls) in files.sorted(by: { $0.key < $1.key }) {
      guard let localization = localizations.first(where: {
        let ascLocale = Self.attribute($0, "locale") as? String ?? ""
        return ascLocale == locale || ascLocale.hasPrefix(locale + "-") || locale.hasPrefix(ascLocale)
      }), let localizationID = localization["id"] as? String else {
        progress("\(locale): no matching localization on the version, skipped")
        continue
      }
      let sets = Self.data(try await request(
        "GET", "/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets"))
      // One set per display type: the iPhone's and the iPad's pictures go to their own sets, in the files' order.
      var types: [String] = []
      var byType: [String: [URL]] = [:]
      for url in urls {
        let size = ScreenshotLibrary.pixelSize(url)
        let type = Self.displayType(width: size.0, height: size.1, platform: platform)
        if byType[type] == nil { types.append(type) }
        byType[type, default: []].append(url)
      }
      if replaceExisting {
        // A smaller display's set of the same device (an iPhone 6.1" beside the 6.9" uploaded here) is shown instead
        // of the larger pictures scaled down: one left from an older version keeps its old pictures on the store.
        let families = Set(types.map(Self.displayFamily))
        for set in sets {
          guard let type = Self.attribute(set, "screenshotDisplayType") as? String, !types.contains(type),
                families.contains(Self.displayFamily(type)), let id = set["id"] as? String
          else { continue }
          _ = try await request("DELETE", "/v1/appScreenshotSets/\(id)")
          progress("\(locale): removed the older \(type) screenshots")
        }
      }
      for type in types {
        var setID = sets.first { Self.attribute($0, "screenshotDisplayType") as? String == type }?["id"] as? String
        if setID == nil {
          let created = try await request("POST", "/v1/appScreenshotSets", body: [
            "data": ["type": "appScreenshotSets", "attributes": ["screenshotDisplayType": type],
                     "relationships": ["appStoreVersionLocalization": ["data": ["type": "appStoreVersionLocalizations", "id": localizationID]]]],
          ])
          setID = Self.data(created).first?["id"] as? String
        }
        guard let setID else { continue }
        if replaceExisting {
          let existing = Self.data(try await request("GET", "/v1/appScreenshotSets/\(setID)/appScreenshots"))
          for shot in existing {
            if let id = shot["id"] as? String { _ = try await request("DELETE", "/v1/appScreenshots/\(id)") }
          }
        }
        for url in byType[type] ?? [] {
          try await upload(url, as: "appScreenshots", relationship: ("appScreenshotSet", "appScreenshotSets", setID))
          progress("\(locale): uploaded \(url.lastPathComponent) (\(type))")
        }
      }
    }
  }

  /// Uploads a file through App Store Connect's reservations (screenshots, App Review attachments): reserve it under
  /// its parent, send its parts where the reservation says, then mark it uploaded with its checksum.
  func upload(_ url: URL, as type: String, relationship: (key: String, type: String, id: String)) async throws {
    let data = try Data(contentsOf: url)
    let reserved = try await request("POST", "/v1/\(type)", body: [
      "data": ["type": type, "attributes": ["fileName": url.lastPathComponent, "fileSize": data.count],
               "relationships": [relationship.key: ["data": ["type": relationship.type, "id": relationship.id]]]],
    ])
    guard let shot = Self.data(reserved).first, let shotID = shot["id"] as? String,
          let operations = Self.attribute(shot, "uploadOperations") as? [[String: Any]]
    else { throw Failure(message: "App Store Connect did not reserve \(url.lastPathComponent).") }
    for operation in operations {
      guard let target = (operation["url"] as? String).flatMap(URL.init(string:)),
            let offset = operation["offset"] as? Int, let length = operation["length"] as? Int
      else { continue }
      var put = URLRequest(url: target)
      put.httpMethod = operation["method"] as? String ?? "PUT"
      for header in operation["requestHeaders"] as? [[String: String]] ?? [] {
        if let name = header["name"], let value = header["value"] { put.setValue(value, forHTTPHeaderField: name) }
      }
      let (_, response) = try await URLSession.shared.upload(for: put, from: data.subdata(in: offset..<(offset + length)))
      guard ((response as? HTTPURLResponse)?.statusCode ?? 0) < 300 else {
        throw Failure(message: "Uploading \(url.lastPathComponent) failed.")
      }
    }
    let checksum = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    _ = try await request("PATCH", "/v1/\(type)/\(shotID)", body: [
      "data": ["type": type, "id": shotID, "attributes": ["uploaded": true, "sourceFileChecksum": checksum]],
    ])
  }

  // MARK: Apps and versions

  /// App Store Connect's platform name.
  static func ascPlatform(_ platform: String) -> String {
    switch platform {
    case "macos": "MAC_OS"
    case "tvos": "TV_OS"
    case "visionos": "VISION_OS"
    default: "IOS"
    }
  }

  /// The states a version's text, screenshots and build can change in.
  static let editableStates: Set<String> = [
    "PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY",
  ]

  static func state(of version: [String: Any]) -> String {
    attribute(version, "appVersionState") as? String ?? attribute(version, "appStoreState") as? String ?? ""
  }

  /// The app with this bundle ID, or nil. App Store Connect's filter matches loosely (`dev.v57.dev` answers every
  /// `dev.v57.*` app, Hub's first), so the answer is the one whose bundle ID is the same.
  func app(bundleID: String) async throws -> [String: Any]? {
    let encoded = bundleID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? bundleID
    let apps = Self.data(try await request("GET", "/v1/apps?filter[bundleId]=\(encoded)&limit=200"))
    let id = { (app: [String: Any]) in Self.attribute(app, "bundleId") as? String ?? "" }
    return apps.first { id($0) == bundleID } ?? apps.first { id($0).caseInsensitiveCompare(bundleID) == .orderedSame }
  }

  func appID(bundleID: String) async throws -> String {
    guard let id = try await app(bundleID: bundleID)?["id"] as? String else {
      throw Failure(message: "App Store Connect has no app with the bundle ID \(bundleID). Add it in App Store Connect ▸ Apps first.")
    }
    return id
  }

  /// The app's version `versionString` on a platform, made when the app has none: the version in preparation is
  /// renamed to it (App Store Connect keeps one per platform), else a new one is made. Answers its id and state.
  func version(_ versionString: String, appID: String, platform: String, progress: @Sendable (String) -> Void) async throws
    -> (id: String, state: String)
  {
    let versions = Self.data(try await request(
      "GET", "/v1/apps/\(appID)/appStoreVersions?filter[platform]=\(Self.ascPlatform(platform))&limit=50"))
    if let match = versions.first(where: { Self.attribute($0, "versionString") as? String == versionString }),
       let id = match["id"] as? String {
      return (id, Self.state(of: match))
    }
    if let open = versions.first(where: { Self.editableStates.contains(Self.state(of: $0)) }), let id = open["id"] as? String {
      let old = Self.attribute(open, "versionString") as? String ?? ""
      _ = try await request("PATCH", "/v1/appStoreVersions/\(id)", body: [
        "data": ["type": "appStoreVersions", "id": id, "attributes": ["versionString": versionString]],
      ])
      progress("Renamed version \(old) in preparation to \(versionString)")
      return (id, Self.state(of: open))
    }
    let created = try await request("POST", "/v1/appStoreVersions", body: [
      "data": [
        "type": "appStoreVersions",
        "attributes": ["platform": Self.ascPlatform(platform), "versionString": versionString],
        "relationships": ["app": ["data": ["type": "apps", "id": appID]]],
      ],
    ])
    guard let version = Self.data(created).first, let id = version["id"] as? String else {
      throw Failure(message: "App Store Connect did not make version \(versionString).")
    }
    progress("Made version \(versionString)")
    return (id, Self.state(of: version))
  }
}

// MARK: - Sheet

/// Upload… in the Screenshots tab: which locales go, whether the version's
/// existing pictures are replaced, and the progress.
struct AppStoreUploadSheet: View {
  let root: URL
  let library: ScreenshotLibrary?
  @Environment(\.kitDismiss) private var dismiss
  @State private var replace = true
  @State private var lines: [String] = []
  @State private var isUploading = false
  @State private var error: String?
  @State private var done = false
  /// release.env, nil when the project has none; the key fields edit it.
  @State private var config: ReleaseConfig?
  @State private var savedConfig: ReleaseConfig?

  private var hasKey: Bool { config.map { !$0["ASC_KEY_ID"].isEmpty && !$0["ASC_KEY_PATH"].isEmpty } ?? false }

  var body: some View {
    let finals = finalFiles()
    KitSheet(
      title: "Upload to App Store Connect",
      meta: "Replaces the screenshots of the app's version in Prepare for Submission, one display type per size, for \(finals.count) languages.",
      systemImage: "icloud.and.arrow.up", width: 520
    ) {
      FormCard("Pictures") {
        ForEach(finals.keys.sorted(), id: \.self) { locale in
          GroupRow(Locale.current.localizedString(forIdentifier: locale) ?? locale) {
            Text("\(finals[locale]?.count ?? 0) pictures").foregroundStyle(.kitSecondary)
          }
        }
      }
      .controlSize(.small)
      if config == nil {
        FormCard {
          FormRow(
            "No release.env", help: "Set it up in Workflows ▸ Release Settings first.",
            systemImage: "exclamationmark.triangle", hue: .orange)
        }
      } else if !hasKey || savedConfig != config {
        // Shell's key import: choose the .p8, check it with Apple; saved to release.env on Upload.
        FormCard("App Store Connect API key") {
          AppStoreConnectKeyFields(config: Binding(get: { config ?? ReleaseConfig() }, set: { config = $0 }), offersNotary: false)
        }
      }
      FormCard {
        GroupRow("Delete the version's current screenshots first") {
          Toggle("Delete the version's current screenshots first", isOn: $replace)
            .labelsHidden().toggleStyle(.kitSwitch)
        }
      }
      if !lines.isEmpty {
        ScrollView {
          Text(lines.joined(separator: "\n"))
            .kitFont(.monoSmall)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: 120)
        .kitSurface(.card, cornerRadius: KitMetrics.radiusCard)
      }
    } footer: {
      if let error {
        SheetStatus(error, systemImage: "exclamationmark.triangle", status: .failed)
      } else if isUploading {
        SheetStatus("Uploading…", systemImage: "icloud.and.arrow.up", status: .working)
      } else if done {
        SheetStatus("Uploaded", systemImage: "icloud.and.arrow.up", status: .done)
      }
      Button(done ? "Done" : "Cancel") { dismiss() }
        .keyboardShortcut(.cancelAction)
      if !done {
        Button("Upload") { Task { await upload(finals) } }
          .buttonStyle(.kitPrimary)
          .keyboardShortcut(.defaultAction)
          .disabled(isUploading || finals.isEmpty || !hasKey)
      }
    }
    .task {
      config = ReleaseConfig.load(from: root)
      savedConfig = config
    }
  }

  private func finalFiles() -> [String: [URL]] {
    library?.uploadFiles(platform: config?.appStorePlatform ?? "macos") ?? [:]
  }

  private func upload(_ files: [String: [URL]]) async {
    guard let config else { return }
    isUploading = true
    error = nil
    defer { isUploading = false }
    do {
      if config != savedConfig {
        try config.save(to: root)
        savedConfig = config
      }
      let api = try AppStoreConnectAPI(config: config)
      let bundleID = try await Self.bundleID(root: root, config: config)
      lines.append("App \(bundleID)")
      try await api.uploadScreenshots(
        bundleID: bundleID, platform: config.appStorePlatform,
        files: files, replaceExisting: replace
      ) { line in
        Task { @MainActor in lines.append(line) }
      }
      lines.append("Done.")
      done = true
    } catch {
      self.error = error.localizedDescription
    }
  }

  /// PRODUCT_BUNDLE_IDENTIFIER of the release scheme.
  static func bundleID(root: URL, config: ReleaseConfig) async throws -> String {
    var arguments: [String] = []
    if !config["WORKSPACE"].isEmpty { arguments += ["-workspace", config["WORKSPACE"]] }
    else if !config["PROJECT"].isEmpty { arguments += ["-project", config["PROJECT"]] }
    arguments += ["-scheme", config["SCHEME"], "-showBuildSettings"]
    let result = await LineProcess.run("/usr/bin/xcodebuild", arguments, directory: root)
    let line = result.output.split(separator: "\n").first { $0.contains(" PRODUCT_BUNDLE_IDENTIFIER = ") }
    guard let id = line?.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces), !id.isEmpty else {
      throw AppStoreConnectAPI.Failure(message: "Could not read the app's bundle ID from the scheme \(config["SCHEME"]).")
    }
    return id
  }
}
