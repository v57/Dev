//
//  AppStoreSubmission.swift
//  Dev
//

import Foundation

/// What App Store Connect asks for before a version can be submitted that Store Text doesn't hold: the content rights
/// declaration (App Information), a price (Pricing and Availability; only free, and only when the app has none) and the
/// version's build's export compliance answer (when the build has none: the Info.plist's
/// `ITSAppUsesNonExemptEncryption` answers it for later builds). Each is sent only when it's missing or different, and
/// nothing is submitted for review. App Privacy has no API.
nonisolated enum AppStoreSubmission {
  struct Answers: Sendable {
    /// Whether the app shows, contains or accesses third-party content; nil leaves the declaration alone.
    var thirdPartyContent: Bool?
    /// Free in every territory, when the app has no price yet.
    var free = false
    /// The build's export compliance answer; nil leaves it alone.
    var usesNonExemptEncryption: Bool?
  }

  static func apply(
    api: AppStoreConnectAPI, bundleID: String, platform: String, version wanted: String?, answers: Answers
  ) async throws -> [String] {
    guard let app = try await api.app(bundleID: bundleID), let appID = app["id"] as? String else {
      throw AppStoreConnectAPI.Failure(message: "App Store Connect has no app with the bundle ID \(bundleID).")
    }
    var lines: [String] = []

    if let third = answers.thirdPartyContent {
      let wantedRights = third ? "USES_THIRD_PARTY_CONTENT" : "DOES_NOT_USE_THIRD_PARTY_CONTENT"
      if AppStoreConnectAPI.attribute(app, "contentRightsDeclaration") as? String == wantedRights {
        lines.append("Content rights: already \(wantedRights)")
      } else {
        _ = try await api.request("PATCH", "/v1/apps/\(appID)", body: [
          "data": ["type": "apps", "id": appID, "attributes": ["contentRightsDeclaration": wantedRights]],
        ])
        lines.append("Content rights: set to \(wantedRights)")
      }
    }

    if answers.free {
      let prices = try? await api.request("GET", "/v1/appPriceSchedules/\(appID)/manualPrices?limit=1")
      if let prices, !AppStoreConnectAPI.data(prices).isEmpty {
        // A price already chosen stays: changing what the app costs is the developer's call in App Store Connect.
        lines.append("Price: the app already has one; left as it is")
      } else {
        let point = try await freePricePoint(api: api, appID: appID)
        let priceID = "${free}"
        _ = try await api.request("POST", "/v1/appPriceSchedules", body: [
          "data": [
            "type": "appPriceSchedules",
            "relationships": [
              "app": ["data": ["type": "apps", "id": appID]],
              "baseTerritory": ["data": ["type": "territories", "id": "USA"]],
              "manualPrices": ["data": [["type": "appPrices", "id": priceID]]],
            ],
          ],
          "included": [[
            "type": "appPrices", "id": priceID, "attributes": ["startDate": NSNull()],
            "relationships": ["appPricePoint": ["data": ["type": "appPricePoints", "id": point]]],
          ]],
        ])
        lines.append("Price: free (base territory United States, every other territory follows it)")
      }
    }

    if let encryption = answers.usesNonExemptEncryption {
      let versions = AppStoreConnectAPI.data(try await api.request(
        "GET", "/v1/apps/\(appID)/appStoreVersions?filter[platform]=\(AppStoreConnectAPI.ascPlatform(platform))&limit=20&include=build"))
      let chosen = wanted.flatMap { wanted in versions.first { AppStoreConnectAPI.attribute($0, "versionString") as? String == wanted } }
        ?? versions.first { AppStoreConnectAPI.editableStates.contains(AppStoreConnectAPI.state(of: $0)) }
      let buildID = (((chosen?["relationships"] as? [String: Any])?["build"] as? [String: Any])?["data"] as? [String: Any])?["id"]
        as? String
      if let buildID {
        let build = AppStoreConnectAPI.data(try await api.request("GET", "/v1/builds/\(buildID)")).first ?? [:]
        let number = AppStoreConnectAPI.attribute(build, "version") as? String ?? buildID
        if let current = AppStoreConnectAPI.attribute(build, "usesNonExemptEncryption") as? Bool {
          lines.append(current == encryption
            ? "Export compliance: build \(number) already answers \(current)"
            : "Export compliance: build \(number) already answers \(current); App Store Connect keeps a build's answer, so a new build is needed")
        } else {
          _ = try await api.request("PATCH", "/v1/builds/\(buildID)", body: [
            "data": ["type": "builds", "id": buildID, "attributes": ["usesNonExemptEncryption": encryption]],
          ])
          lines.append("Export compliance: build \(number) answers usesNonExemptEncryption \(encryption)")
        }
      } else {
        lines.append("Export compliance: no build attached to the version in preparation on \(platform)")
      }
    }
    return lines
  }

  /// The app's free price point in the United States.
  private static func freePricePoint(api: AppStoreConnectAPI, appID: String) async throws -> String {
    var next: String? = "/v1/apps/\(appID)/appPricePoints?filter[territory]=USA&limit=200"
    while let path = next {
      let page = try await api.request("GET", path)
      for point in AppStoreConnectAPI.data(page) {
        if let price = AppStoreConnectAPI.attribute(point, "customerPrice") as? String, Double(price) == 0,
           let id = point["id"] as? String {
          return id
        }
      }
      next = (page["links"] as? [String: Any])?["next"] as? String
    }
    throw AppStoreConnectAPI.Failure(message: "App Store Connect lists no free price point for the United States.")
  }
}
