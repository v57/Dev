import CryptoKit
import Foundation
import GitHubKit
import Testing

@testable import DevApp

/// `.dev/store/` in a temporary project, and the services against stubbed requests: nothing here reaches a network.
@Suite struct StoreTextTests {
  private func project() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private func file(_ root: URL, _ path: String) -> String? {
    try? String(contentsOf: root.appendingPathComponent(StoreTexts.path).appendingPathComponent(path), encoding: .utf8)
  }

  // MARK: Files

  @Test func aNewTextIsAPrivateDraftAndTheIgnoreRuleComesFirst() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write("Dev\n\n", at: StoreAddress(field: .name))
    #expect(file(root, "private/en-US/name.txt") == "Dev\n")
    #expect(file(root, "en-US/name.txt") == nil)
    #expect(file(root, ".gitignore")?.contains("/private/") == true)
    #expect(texts.entry(StoreAddress(field: .name)) == .init(text: "Dev", isPrivate: true))
  }

  @Test func gitReallyIgnoresPrivateFiles() async throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    _ = await LineProcess.run("/usr/bin/git", ["init", "-q"], directory: root)
    try texts.write("Hello testers", at: StoreAddress(field: .testers, version: "1.0"))
    try texts.write("A description", at: StoreAddress(field: .description), ready: true)
    let status = await LineProcess.run("/usr/bin/git", ["status", "--porcelain", "-uall"], directory: root)
    #expect(status.output.contains(".dev/store/en-US/description.txt"))
    #expect(!status.output.contains("private"))
    #expect(!status.output.contains("testers"))
  }

  @Test func readyMovesEveryLocaleAndDraftMovesThemBack() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    var settings = StoreSettings()
    settings.locales = ["de-DE"]
    try texts.save(settings)
    try texts.write("Hello", at: StoreAddress(field: .description))
    try texts.writeTranslation(
      "Hallo", at: StoreAddress(field: .description, locale: "de-DE"), sourceText: "Hello", sourceIsPrivate: true)

    try texts.setReady(true, field: .description)
    #expect(file(root, "en-US/description.txt") == "Hello\n")
    #expect(file(root, "de-DE/description.txt") == "Hallo\n")
    #expect(file(root, "private/de-DE/description.txt") == nil)
    #expect(texts.translationState(of: StoreAddress(field: .description, locale: "de-DE")) == .current)

    try texts.setReady(false, field: .description)
    #expect(file(root, "private/en-US/description.txt") == "Hello\n")
    #expect(file(root, "en-US/description.txt") == nil)
    #expect(texts.translationState(of: StoreAddress(field: .description, locale: "de-DE")) == .current)
  }

  @Test func reviewNotesAndTesterMessagesNeverLeavePrivate() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write("Log in as demo", at: StoreAddress(field: .reviewNotes), ready: true)
    try texts.write("Try this", at: StoreAddress(field: .testers, version: "1.0"), ready: true)
    #expect(file(root, "private/en-US/review-notes.txt") != nil)
    #expect(file(root, "en-US/review-notes.txt") == nil)
    #expect(file(root, "en-US/versions/1.0/testers.txt") == nil)
    #expect(throws: StoreTextError.self) { try texts.setReady(true, field: .reviewNotes) }
  }

  @Test func theBaseTextsReadBackEvenWhenNoDestinationTakesThem() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    var settings = texts.settings()
    settings.destinations = [.github]
    try texts.save(settings)
    try texts.write("Dev", at: StoreAddress(field: .name), ready: true)
    try texts.write("Try this", at: StoreAddress(field: .testers, version: "1.0"), ready: false)
    #expect(StoreMCP.report(texts, version: "1.0", field: .name).isEmpty)
    #expect(StoreMCP.base(texts, version: "1.0", field: .name).first?["text"] as? String == "Dev")
    let testers = StoreMCP.base(texts, version: "1.0", field: .testers).first
    #expect(testers?["text"] as? String == "Try this")
    #expect(testers?["private"] as? Bool == true)
    #expect(StoreMCP.base(texts, version: nil, field: .testers).isEmpty)
  }

  @Test func anEditStaysWhereTheTextIsAndAnEmptyTextRemovesIt() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    let address = StoreAddress(field: .subtitle)
    try texts.write("One", at: address, ready: true)
    try texts.write("Two", at: address)
    #expect(file(root, "en-US/subtitle.txt") == "Two\n")
    try texts.write("", at: address)
    #expect(texts.entry(address) == nil)
    #expect(!FileManager.default.fileExists(atPath: texts.folder.appendingPathComponent("en-US").path))
  }

  @Test func pathsCantLeaveTheFolder() throws {
    let texts = StoreTexts(root: try project())
    #expect(throws: StoreTextError.self) { try texts.write("x", at: StoreAddress(field: .name, locale: "../../evil")) }
    #expect(throws: StoreTextError.self) { try texts.write("x", at: StoreAddress(field: .changelog, version: "../x")) }
    #expect(throws: StoreTextError.self) { try texts.write("x", at: StoreAddress(field: .changelog)) }
    #expect(throws: StoreTextError.self) { try texts.write("x", at: StoreAddress(field: .name, locale: ".hidden")) }
  }

  @Test func keywordsAreOnePerLineWhateverIsPasted() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write("swift, xcode,\nrelease", at: StoreAddress(field: .keywords), ready: true)
    #expect(file(root, "en-US/keywords.txt") == "swift\nxcode\nrelease\n")
  }

  @Test func versionsSortNewestFirstAcrossBothFolders() throws {
    let texts = StoreTexts(root: try project())
    try texts.write("a", at: StoreAddress(field: .changelog, version: "1.9.0"), ready: true)
    try texts.write("b", at: StoreAddress(field: .changelog, version: "1.10.0"))
    #expect(texts.versions() == ["1.10.0", "1.9.0"])
  }

  // MARK: Resolving

  @Test func theMostSpecificTextWins() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    var settings = StoreSettings()
    settings.locales = ["de-DE"]
    try texts.save(settings)
    let base = StoreAddress(field: .description)
    try texts.write("Base", at: base)
    #expect(texts.resolved(.description, destination: .appStore).text == "Base")
    #expect(texts.resolved(.description, destination: .appStore).origin == .base)
    #expect(texts.resolved(.description, locale: "de-DE").origin == .base)

    try texts.write("Apple", at: StoreAddress(field: .description, destination: .appStore))
    #expect(texts.resolved(.description, destination: .appStore).text == "Apple")
    #expect(texts.resolved(.description, destination: .github).text == "Base")
    #expect(texts.resolved(.description, destination: .appStore, locale: "de-DE").origin == .baseOverride)

    // A translation of the base text beats the English override.
    try texts.write("Deutsch", at: StoreAddress(field: .description, locale: "de-DE"))
    #expect(texts.resolved(.description, destination: .appStore, locale: "de-DE").text == "Deutsch")
    try texts.write("Apfel", at: StoreAddress(field: .description, destination: .appStore, locale: "de-DE"))
    #expect(texts.resolved(.description, destination: .appStore, locale: "de-DE").text == "Apfel")
    #expect(texts.resolved(.description, destination: .googlePlay, locale: "de-DE").text == "Deutsch")
  }

  @Test func aChangedSourceMakesATranslationOutdatedAndHandTextIsLeftAlone() throws {
    let texts = StoreTexts(root: try project())
    var settings = StoreSettings()
    settings.locales = ["de-DE"]
    try texts.save(settings)
    try texts.write("Hello", at: StoreAddress(field: .description), ready: true)
    try texts.write("Sub", at: StoreAddress(field: .subtitle), ready: true)
    let german = StoreAddress(field: .description, locale: "de-DE")
    #expect(StoreTranslator.work(in: texts, locale: "de-DE", version: nil).map(\.address.field).sorted { $0.rawValue < $1.rawValue } == [.description, .subtitle])

    try texts.writeTranslation("Hallo", at: german, sourceText: "Hello", sourceIsPrivate: false)
    #expect(texts.translationState(of: german) == .current)
    #expect(StoreTranslator.work(in: texts, locale: "de-DE", version: nil).map(\.address.field) == [.subtitle])

    try texts.write("Hello there", at: StoreAddress(field: .description))
    #expect(texts.translationState(of: german) == .outdated)
    #expect(StoreTranslator.work(in: texts, locale: "de-DE", version: nil).contains { $0.address == german })

    try texts.forgetTranslationSource(of: german)
    #expect(texts.translationState(of: german) == .manual)
    #expect(!StoreTranslator.work(in: texts, locale: "de-DE", version: nil).contains { $0.address == german })
  }

  // MARK: Limits

  @Test func limitsCountAsTheDestinationReceives() {
    let keywords = StoreDestination.appStore.slot(.keywords)?.limit
    // Commas count, a line break doesn't, and ü is two bytes.
    let count = keywords?.count("für\nswift", field: .keywords)
    #expect(count?.used == 10)
    #expect(count?.unit == "bytes")
    #expect(StoreDestination.appStore.slot(.name)?.limit?.count(String(repeating: "a", count: 31), field: .name).isOver == true)
    #expect(StoreDestination.appStore.slot(.name)?.limit?.count(String(repeating: "a", count: 30), field: .name).isOver == false)
    #expect(StoreDestination.googlePlay.slot(.subtitle)?.limit == .characters(80))
    #expect(StoreDestination.googlePlay.slot(.changelog)?.limit == .characters(500))
    #expect(StoreDestination.microsoftStore.slot(.description)?.limit == .characters(10_000))
    let topics = StoreDestination.github.slot(.keywords)?.limit?.count(
      StoreLists.text((0..<21).map { "t\($0)" }), field: .keywords)
    #expect(topics?.used == 21)
    #expect(topics?.isOver == true)
    let longTopic = StoreDestination.github.slot(.keywords)?.limit?.count(String(repeating: "a", count: 51), field: .keywords)
    #expect(longTopic?.isOver == true)
    #expect(longTopic?.longItem != nil)
  }

  @Test func aReportCoversEveryDestinationAndLocale() throws {
    let texts = StoreTexts(root: try project())
    var settings = StoreSettings()
    settings.locales = ["ja"]
    settings.destinations = [.appStore, .github]
    try texts.save(settings)
    try texts.write(String(repeating: "x", count: 40), at: StoreAddress(field: .subtitle))
    let rows = texts.report(version: nil, field: .subtitle)
    #expect(rows.map(\.destination) == [.appStore, .appStore, .github])
    #expect(rows[0].count?.isOver == true)
    #expect(rows[2].count?.isOver == false)
  }

  // MARK: Publish and import plans

  @Test func aPlanShowsOnlyWhatDiffersAndNeverClears() throws {
    let texts = StoreTexts(root: try project())
    var settings = StoreSettings()
    settings.locales = ["de-DE"]
    try texts.save(settings)
    try texts.write("Dev", at: StoreAddress(field: .name))
    try texts.write("New description", at: StoreAddress(field: .description))
    try texts.write("a\nb", at: StoreAddress(field: .keywords))
    var live = StoreLive()
    live.locales = ["en-US", "de"]
    live.texts = [
      .init(field: .name, locale: "en-US"): "Dev",
      .init(field: .description, locale: "en-US"): "Old description",
      .init(field: .keywords, locale: "en-US"): "a,b",
      .init(field: .subtitle, locale: "en-US"): "Live only",
    ]
    let plan = texts.publishPlan(destination: .appStore, live: live, version: nil)
    let base = plan.changes.filter { $0.locale == "en-US" }
    #expect(base.map(\.field) == [.description])
    #expect(base.first?.old == "Old description")
    #expect(base.first?.new == "New description")
    #expect(base.first?.liveLocale == "en-US")
    // A name isn't translated: every locale gets it, under the service's own code.
    let german = plan.changes.filter { $0.locale == "de-DE" }
    #expect(german.map(\.field) == [.name])
    #expect(german.first?.liveLocale == "de")
    // The German listing keeps what it has rather than getting English.
    #expect(plan.skipped.contains { $0.hasPrefix("Description · de-DE") })
    #expect(plan.overLimit.isEmpty)
  }

  @Test func aDocumentedLimitStopsAPublishAndAnEstimateDoesNot() throws {
    let texts = StoreTexts(root: try project())
    try texts.write(String(repeating: "x", count: 31), at: StoreAddress(field: .name))
    try texts.write(String(repeating: "y", count: 400), at: StoreAddress(field: .subtitle, destination: .github))
    #expect(texts.publishPlan(destination: .appStore, live: StoreLive(), version: nil).overLimit.count == 1)
    let github = texts.publishPlan(destination: .github, live: StoreLive(), version: nil)
    #expect(github.overLimit.isEmpty)
    #expect(github.changes.count == 1)
  }

  @Test func fieldsTheServiceWontTakeAreListedNotSent() throws {
    let texts = StoreTexts(root: try project())
    try texts.write("https://example.com/privacy", at: StoreAddress(field: .privacyURL))
    try texts.write("Notes", at: StoreAddress(field: .changelog, version: "1.0"))
    var live = StoreLive()
    live.readOnly[.changelog] = "No release yet"
    let plan = texts.publishPlan(destination: .googlePlay, live: live, version: "1.0")
    #expect(plan.changes.isEmpty)
    #expect(plan.manual.map(\.field) == [.privacyURL])
    #expect(plan.skipped == ["Release Notes: No release yet"])
  }

  @Test func importFillsWhatsEmptyAndOverridesWhatDiffers() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write("Mine", at: StoreAddress(field: .description), ready: true)
    try texts.write("Same", at: StoreAddress(field: .subtitle), ready: true)
    var live = StoreLive()
    live.version = "1.2"
    live.locales = ["en-US", "fr-FR"]
    live.texts = [
      .init(field: .name, locale: "en-US"): "Dev",
      .init(field: .subtitle, locale: "en-US"): "Same",
      .init(field: .description, locale: "en-US"): "Theirs",
      .init(field: .keywords, locale: "en-US"): "a,b",
      .init(field: .description, locale: "fr-FR"): "Le leur",
      .init(field: .changelog, locale: "en-US"): "Fixed",
      .init(field: .reviewNotes, locale: nil): "Reviewer note",
    ]
    let items = texts.importPlan(destination: .appStore, live: live)
    #expect(!items.contains { $0.address.field == .subtitle })
    try texts.apply(items)

    #expect(file(root, "en-US/description.txt") == "Mine\n")
    #expect(file(root, "en-US/description.appstore.txt") == "Theirs\n")
    #expect(file(root, "en-US/name.txt") == "Dev\n")
    #expect(file(root, "en-US/keywords.txt") == "a\nb\n")
    #expect(file(root, "fr-FR/description.txt") == "Le leur\n")
    #expect(file(root, "en-US/versions/1.2/changelog.txt") == "Fixed\n")
    // What's live is public, but review notes stay private.
    #expect(file(root, "private/en-US/review-notes.txt") == "Reviewer note\n")
    #expect(StoreTexts(root: root).settings().locales == ["fr-FR"])

    // A second import has nothing left to say.
    #expect(StoreTexts(root: root).importPlan(destination: .appStore, live: live).isEmpty)
  }

  @Test func publishedTextJoinsTheRepository() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write("Notes", at: StoreAddress(field: .changelog, version: "1.0"))
    try texts.write("Try it", at: StoreAddress(field: .testers, version: "1.0"))
    let changes = [
      StoreChange(field: .changelog, title: "", new: "Notes"), StoreChange(field: .testers, title: "", new: "Try it"),
    ]
    try texts.markPublished(changes, destination: .appStore, version: "1.0")
    #expect(file(root, "en-US/versions/1.0/changelog.txt") == "Notes\n")
    #expect(file(root, "private/en-US/versions/1.0/testers.txt") == "Try it\n")
  }

  @Test func localeCodesMatchAcrossServices() {
    #expect(StoreLocale.match("de-DE", in: ["de", "en-US"]) == "de")
    #expect(StoreLocale.match("en-us", in: ["en-GB", "en-US"]) == "en-US")
    #expect(StoreLocale.match("ja", in: ["en-US"]) == nil)
  }

  // MARK: Placeholders

  @Test func aPlaceholderStopsAPublishAndNamesItsFields() throws {
    let texts = StoreTexts(root: try project())
    var settings = StoreSettings()
    settings.locales = ["de-DE"]
    try texts.save(settings)
    try texts.write("Dev", at: StoreAddress(field: .name))
    try texts.write("[TODO user: what the app does]", at: StoreAddress(field: .description))
    try texts.write("Ein Werkzeug [todo]", at: StoreAddress(field: .description, locale: "de-DE"))
    try texts.write("Fixed it", at: StoreAddress(field: .changelog, version: "1.0"))
    let plan = texts.publishPlan(destination: .appStore, live: StoreLive(), version: "1.0")
    #expect(Set(plan.placeholders) == ["Description · en-US", "Description · de-DE"])
    #expect(plan.changes.contains { $0.field == .name })
    #expect(throws: StoreTextError.self) { try StorePlaceholder.refuse(plan.changes) }
    #expect(StorePlaceholder.message(plan.placeholders).contains("Description · en-US"))
    // Without them the plan may go.
    try texts.write("A developer toolbox", at: StoreAddress(field: .description))
    try texts.write("Ein Werkzeug", at: StoreAddress(field: .description, locale: "de-DE"))
    #expect(texts.publishPlan(destination: .appStore, live: StoreLive(), version: "1.0").placeholders.isEmpty)
  }

  @Test func aPlaceholderInAnAnswerIsCaughtButOneInItsNotesIsNot() throws {
    let texts = StoreTexts(root: try project())
    try texts.write(#"{"notes": "[TODO user: check]", "unrestrictedWebAccess": false}"#, at: StoreAddress(field: .ageRating))
    #expect(texts.publishPlan(destination: .appStore, live: StoreLive(), version: nil).placeholders.isEmpty)
    try texts.write(
      #"{"firstName": "[TODO user: first name]", "signInRequired": false}"#,
      at: StoreAddress(field: .reviewContact))
    #expect(texts.publishPlan(destination: .appStore, live: StoreLive(), version: nil).placeholders == ["App Review Contact"])
  }

  @Test func appStoreConnectAndGitHubRefuseAPlaceholderBeforeAnyRequest() async throws {
    let change = StoreChange(field: .description, title: "Description", locale: "en-US", liveLocale: "en-US", new: "[TODO: write]")
    let store = appStoreStub()
    await #expect(throws: StoreTextError.self) {
      try await appStore(store).publish([change], version: "1.2") { _ in }
    }
    #expect(store.sent.isEmpty)

    let github = Stub([:])
    let service = GitHubStoreText(repository: "v57/Dev", token: "t", send: github.send)
    await #expect(throws: StoreTextError.self) {
      try await service.publish([
        StoreChange(field: .subtitle, title: "Description", new: "A toolbox"),
        StoreChange(field: .changelog, title: "Release Notes", new: "- [TODO user: the highlights]"),
      ], version: "1.0") { _ in }
    }
    #expect(github.sent.isEmpty)
  }

  @Test func aGitHubReleaseWithPlaceholderNotesIsNeverPublished() async throws {
    let root = try project()
    let notes = root.appendingPathComponent("changelog.txt")
    try "- [TODO user: the highlights]\n".write(to: notes, atomically: true, encoding: .utf8)
    let transport = RecordingTransport()
    let request = GitHubReleaseRequest(
      format: 1, repository: "v57/App", tag: "v1.0", version: "1.0", notesFile: notes.path, files: [])
    await #expect(throws: GitHubReleaseRequest.Problem.self) {
      _ = try await GitHubReleasePublisher.publish(
        request, api: GitHubAPI(token: "t", transport: transport), signingKey: { Data() }, log: { _ in })
    }
    #expect(transport.authorizations.isEmpty)
  }

  @Test func releaseShRefusesPlaceholderReleaseNotes() throws {
    let project = try ReleaseSecurityTests.Project("APP_NAME=App\nSCHEME=App\nGITHUB_REPO=v57/App\n")
    let folder = project.root.appendingPathComponent("build/release/1.0/macos")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: folder.appendingPathComponent("App.zip"))
    try "package\t\(folder.appendingPathComponent("App.zip").path)\n"
      .write(to: folder.appendingPathComponent("artifacts.tsv"), atomically: true, encoding: .utf8)
    let texts = StoreTexts(root: project.root)
    try texts.write("- [TODO user: the highlights]", at: StoreAddress(field: .changelog, version: "1.0"))
    let (output, status) = try project.run(["--version", "1.0", "github"], environment: ["GH_TOKEN": ""])
    #expect(status != 0)
    #expect(output.contains("placeholder"), "\(output)")
    #expect(!output.contains("::publish github"))
  }

  // MARK: Services, stubbed

  /// Answers by "METHOD path" and records everything sent.
  final class Stub: @unchecked Sendable {
    let lock = NSLock()
    var answers: [String: (Int, Any)]
    var sent: [(line: String, body: [String: Any])] = []

    init(_ answers: [String: (Int, Any)]) { self.answers = answers }

    var send: StoreHTTP.Send {
      { [self] request in
        let query = request.url?.query.map { "?" + ($0.removingPercentEncoding ?? $0) } ?? ""
        let path = (request.url?.path ?? "") + query
        let line = "\(request.httpMethod ?? "GET") \(path)"
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return lock.withLock {
          sent.append((line, body))
          let answer = answers[line] ?? (404, ["message": "No stub for \(line)"])
          let data = (try? JSONSerialization.data(withJSONObject: answer.1)) ?? Data()
          return (data, answer.0)
        }
      }
    }

    func writes() -> [(line: String, body: [String: Any])] {
      lock.withLock { sent.filter { !$0.line.hasPrefix("GET") } }
    }
  }

  private func attributes(_ id: String, _ attributes: [String: Any]) -> [String: Any] {
    ["id": id, "attributes": attributes]
  }

  private func appStoreStub() -> Stub {
    Stub([
      "GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [attributes("A1", ["bundleId": "dev.v57.app"])]]),
      "GET /v1/apps/A1/appInfos": (200, ["data": [attributes("I1", ["state": "PREPARE_FOR_SUBMISSION"])]]),
      "GET /v1/appInfos/I1/appInfoLocalizations?limit=50": (200, ["data": [
        attributes("IL1", ["locale": "en-US", "name": "Old Name", "subtitle": "Old Sub"]),
      ]]),
      "GET /v1/appInfos/I1/primaryCategory": (200, ["data": ["id": "UTILITIES"]]),
      "GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=20": (200, ["data": [
        attributes("V2", ["versionString": "1.2", "appVersionState": "PREPARE_FOR_SUBMISSION", "copyright": "2025 Me"]),
        attributes("V1", ["versionString": "1.1", "appVersionState": "READY_FOR_DISTRIBUTION"]),
      ]]),
      "GET /v1/appStoreVersions/V2/appStoreVersionLocalizations?limit=50": (200, ["data": [
        attributes("VL1", ["locale": "en-US", "description": "Old description", "keywords": "a,b", "whatsNew": "Old notes"]),
      ]]),
      "GET /v1/appStoreVersions/V1/appStoreVersionLocalizations?limit=50": (200, ["data": [
        attributes("VL0", ["locale": "en-US", "promotionalText": "Promo"]),
      ]]),
      "GET /v1/appStoreVersions/V2/appStoreReviewDetail": (200, ["data": attributes("R1", ["notes": "Old notes for review"])]),
      "GET /v1/builds?filter[app]=A1&filter[preReleaseVersion.version]=1.2&sort=-uploadedDate&limit=1": (200, ["data": [["id": "B1"]]]),
      "GET /v1/builds/B1/betaBuildLocalizations?limit=50": (200, ["data": [attributes("BL1", ["locale": "en-US", "whatsNew": "Old test"])]]),
      "PATCH /v1/appInfoLocalizations/IL1": (200, ["data": []]),
      "POST /v1/appInfoLocalizations": (201, ["data": []]),
      "PATCH /v1/appStoreVersionLocalizations/VL1": (200, ["data": []]),
      "POST /v1/appStoreVersionLocalizations": (201, ["data": []]),
      "PATCH /v1/appInfos/I1": (200, ["data": []]),
      "PATCH /v1/appStoreVersions/V2": (200, ["data": []]),
      "PATCH /v1/appStoreReviewDetails/R1": (200, ["data": []]),
      "PATCH /v1/betaBuildLocalizations/BL1": (200, ["data": []]),
    ])
  }

  private func appStore(_ stub: Stub) -> AppStoreConnectText {
    AppStoreConnectText(
      api: AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send),
      bundleID: "dev.v57.app", platform: "ios")
  }

  @Test func appStoreConnectReadsEveryField() async throws {
    let live = try await appStore(appStoreStub()).fetch(version: "1.2")
    #expect(live.version == "1.2")
    #expect(live.texts[.init(field: .name, locale: "en-US")] == "Old Name")
    #expect(live.texts[.init(field: .description, locale: "en-US")] == "Old description")
    #expect(live.texts[.init(field: .changelog, locale: "en-US")] == "Old notes")
    #expect(live.texts[.init(field: .testers, locale: "en-US")] == "Old test")
    #expect(live.texts[.init(field: .category, locale: nil)] == "UTILITIES")
    #expect(live.texts[.init(field: .copyright, locale: nil)] == "2025 Me")
    #expect(live.texts[.init(field: .reviewNotes, locale: nil)] == "Old notes for review")
    #expect(live.readOnly.isEmpty)
  }

  @Test func aLiveVersionOnlyTakesItsPromotionalText() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/builds?filter[app]=A1&filter[preReleaseVersion.version]=1.1&sort=-uploadedDate&limit=1"] = (200, ["data": []])
    let live = try await appStore(stub).fetch(version: "1.1")
    #expect(live.readOnly[.description] != nil)
    #expect(live.readOnly[.changelog] != nil)
    #expect(live.readOnly[.promotionalText] == nil)
    #expect(live.readOnly[.testers] != nil)
  }

  @Test func aVersionTheServiceDoesntHaveIsMadeWhenPublished() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/builds?filter[app]=A1&filter[preReleaseVersion.version]=9.9&sort=-uploadedDate&limit=1"] = (200, ["data": []])
    let live = try await appStore(stub).fetch(version: "9.9")
    #expect(live.readOnly[.changelog] == nil)
    #expect(live.summary.contains("9.9"))
    #expect(live.readOnly[.testers] != nil)
    // Without a version named, there's nothing to make.
    #expect(try await appStore(stub).fetch(version: nil).readOnly[.changelog] == nil)
  }

  @Test func publishingToANewVersionRenamesTheOneInPreparation() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/builds?filter[app]=A1&filter[preReleaseVersion.version]=1.3&sort=-uploadedDate&limit=1"] = (200, ["data": []])
    stub.answers["GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=50"] = stub.answers["GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=20"]
    try await appStore(stub).publish(
      [StoreChange(field: .changelog, title: "", locale: "en-US", liveLocale: "en-US", new: "New")], version: "1.3") { _ in }
    let renamed = stub.writes().first { $0.line == "PATCH /v1/appStoreVersions/V2" }
    #expect(((renamed?.body["data"] as? [String: Any])?["attributes"] as? [String: Any])?["versionString"] as? String == "1.3")
  }

  @Test func theReviewAttachmentComparesByFileName() {
    #expect(StoreDestination.appStore.matches(live: "Demo.mp4", local: "~/Movies/Demo.mp4", field: .reviewAttachment))
    #expect(!StoreDestination.appStore.matches(live: "Old.mp4", local: "~/Movies/Demo.mp4", field: .reviewAttachment))
    #expect(StoreDestination.appStore.slot(.reviewAttachment)?.isSent == true)
  }

  @Test func theReviewAttachmentReplacesTheVersionsOther() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/appStoreReviewDetails/R1/appStoreReviewAttachments"] = (200, ["data": [attributes("RA1", ["fileName": "Old.mov"])]])
    stub.answers["DELETE /v1/appStoreReviewAttachments/RA1"] = (204, [:])
    stub.answers["POST /v1/appStoreReviewAttachments"] = (201, ["data": attributes("RA2", ["uploadOperations": [] as [Any]])])
    stub.answers["PATCH /v1/appStoreReviewAttachments/RA2"] = (200, ["data": []])
    let live = try await appStore(stub).fetch(version: "1.2")
    #expect(live.texts[.init(field: .reviewAttachment, locale: nil)] == "Old.mov")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("Review \(UUID().uuidString).mp4")
    try Data("video".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    try await appStore(stub).publish([StoreChange(field: .reviewAttachment, title: "", new: file.path)], version: "1.2") { _ in }
    let lines = stub.writes().map(\.line)
    #expect(lines == [
      "DELETE /v1/appStoreReviewAttachments/RA1", "POST /v1/appStoreReviewAttachments", "PATCH /v1/appStoreReviewAttachments/RA2",
    ])
    let reserved = stub.writes()[1].body["data"] as? [String: Any]
    #expect((reserved?["attributes"] as? [String: Any])?["fileName"] as? String == file.lastPathComponent)
  }

  @Test func anUploadedBuildIsAttachedOnceProcessed() async throws {
    let stub = Stub([
      "GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [attributes("A1", ["bundleId": "dev.v57.app"])]]),
      "GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=50": (200, ["data": [
        attributes("V1", ["versionString": "1.0", "appVersionState": "READY_FOR_DISTRIBUTION"]),
      ]]),
      "POST /v1/appStoreVersions": (201, ["data": attributes("V2", ["versionString": "1.1", "appVersionState": "PREPARE_FOR_SUBMISSION"])]),
      "PATCH /v1/appStoreVersions/V2/relationships/build": (204, [:]),
    ])
    let builds = "GET /v1/builds?filter[app]=A1&filter[version]=877&filter[preReleaseVersion.version]=1.1&filter[preReleaseVersion.platform]=IOS&limit=1"
    stub.answers[builds] = (200, ["data": [] as [Any]])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    let request = AppStoreUploadRequest(bundleID: "dev.v57.app", platform: "ios", version: "1.1", build: "877")
    let polls = Counter()
    try await AppStoreBuildPublisher.attach(request, api: api, poll: 1, timeout: 10, sleep: { _ in
      // Not listed yet, then processing, then valid.
      let count = polls.next()
      stub.lock.withLock {
        stub.answers[builds] = (200, ["data": [attributes("B9", ["processingState": count == 1 ? "PROCESSING" : "VALID"])]])
      }
    }) { _ in }
    #expect(polls.value == 2)
    let writes = stub.writes()
    #expect(writes.map(\.line) == ["POST /v1/appStoreVersions", "PATCH /v1/appStoreVersions/V2/relationships/build"])
    let made = (writes[0].body["data"] as? [String: Any])?["attributes"] as? [String: Any]
    #expect(made?["versionString"] as? String == "1.1" && made?["platform"] as? String == "IOS")
    #expect((writes[1].body["data"] as? [String: Any])?["id"] as? String == "B9")
  }

  @Test func aBuildThatNeverProcessesFailsAfterTheTimeout() async throws {
    let stub = Stub(["GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [attributes("A1", ["bundleId": "dev.v57.app"])]])])
    stub.answers["GET /v1/builds?filter[app]=A1&filter[version]=5&filter[preReleaseVersion.version]=1.0&filter[preReleaseVersion.platform]=IOS&limit=1"] =
      (200, ["data": [attributes("B1", ["processingState": "PROCESSING"])]])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    await #expect(throws: AppStoreConnectAPI.Failure.self) {
      try await AppStoreBuildPublisher.attach(
        AppStoreUploadRequest(bundleID: "dev.v57.app", platform: "ios", version: "1.0", build: "5"), api: api, poll: 1, timeout: 3,
        sleep: { _ in }) { _ in }
    }
    #expect(stub.writes().isEmpty)
    #expect(AppStoreUploadRequest.file(fromMarker: "::publish appstore /tmp/a b.json")?.path == "/tmp/a b.json")
  }

  @Test func theAppIsTheOneWithTheSameBundleIDNotTheFilterFirst() async throws {
    // App Store Connect's filter answers every dev.v57.* app for dev.v57.dev
    let stub = Stub(["GET /v1/apps?filter[bundleId]=dev.v57.dev&limit=200": (200, ["data": [
      attributes("HUB", ["bundleId": "dev.v57.Hub"]), attributes("DEV", ["bundleId": "dev.v57.dev"]),
    ]])])
    stub.answers["GET /v1/apps?filter[bundleId]=dev.v57.other&limit=200"] = (200, ["data": [attributes("HUB", ["bundleId": "dev.v57.Hub"])]])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    #expect(try await api.appID(bundleID: "dev.v57.dev") == "DEV")
    #expect(try await api.app(bundleID: "dev.v57.other") == nil)
  }

  @Test func submissionInfoSetsContentRightsAFreePriceAndTheBuildsExportCompliance() async throws {
    let stub = Stub([
      "GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [attributes("A1", ["bundleId": "dev.v57.app"])]]),
      "PATCH /v1/apps/A1": (200, ["data": [:]]),
      "GET /v1/appPriceSchedules/A1/manualPrices?limit=1": (200, ["data": []]),
      "GET /v1/apps/A1/appPricePoints?filter[territory]=USA&limit=200": (200, [
        "data": [attributes("P099", ["customerPrice": "0.99"])], "links": ["next": "https://api.appstoreconnect.apple.com/v1/next"],
      ]),
      "GET /v1/next": (200, ["data": [attributes("P0", ["customerPrice": "0.0"])]]),
      "POST /v1/appPriceSchedules": (201, ["data": [:]]),
      "GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=20&include=build": (200, ["data": [[
        "id": "V1", "attributes": ["versionString": "1.0", "appVersionState": "PREPARE_FOR_SUBMISSION"],
        "relationships": ["build": ["data": ["type": "builds", "id": "B1"]]],
      ]]]),
      "GET /v1/builds/B1": (200, ["data": attributes("B1", ["version": "243", "usesNonExemptEncryption": NSNull()])]),
      "PATCH /v1/builds/B1": (200, ["data": [:]]),
    ])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    _ = try await AppStoreSubmission.apply(
      api: api, bundleID: "dev.v57.app", platform: "ios", version: nil,
      answers: .init(thirdPartyContent: false, free: true, usesNonExemptEncryption: false))
    let writes = Dictionary(stub.writes().map { ($0.line, $0.body) }, uniquingKeysWith: { first, _ in first })
    #expect(Set(writes.keys) == ["PATCH /v1/apps/A1", "POST /v1/appPriceSchedules", "PATCH /v1/builds/B1"])
    let rights = (writes["PATCH /v1/apps/A1"]?["data"] as? [String: Any])?["attributes"] as? [String: Any]
    #expect(rights?["contentRightsDeclaration"] as? String == "DOES_NOT_USE_THIRD_PARTY_CONTENT")
    let price = (writes["POST /v1/appPriceSchedules"]?["included"] as? [[String: Any]])?.first
    let point = ((price?["relationships"] as? [String: Any])?["appPricePoint"] as? [String: Any])?["data"] as? [String: Any]
    #expect(point?["id"] as? String == "P0")
    let build = (writes["PATCH /v1/builds/B1"]?["data"] as? [String: Any])?["attributes"] as? [String: Any]
    #expect(build?["usesNonExemptEncryption"] as? Bool == false)
  }

  @Test func submissionInfoLeavesAnExistingPriceAndAnsweredBuildAlone() async throws {
    let stub = Stub([
      "GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [
        attributes("A1", ["bundleId": "dev.v57.app", "contentRightsDeclaration": "DOES_NOT_USE_THIRD_PARTY_CONTENT"]),
      ]]),
      "GET /v1/appPriceSchedules/A1/manualPrices?limit=1": (200, ["data": [attributes("M1", [:])]]),
      "GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=20&include=build": (200, ["data": [[
        "id": "V1", "attributes": ["versionString": "1.0", "appVersionState": "PREPARE_FOR_SUBMISSION"],
        "relationships": ["build": ["data": ["type": "builds", "id": "B1"]]],
      ]]]),
      "GET /v1/builds/B1": (200, ["data": attributes("B1", ["version": "243", "usesNonExemptEncryption": true])]),
    ])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    let lines = try await AppStoreSubmission.apply(
      api: api, bundleID: "dev.v57.app", platform: "ios", version: nil,
      answers: .init(thirdPartyContent: false, free: true, usesNonExemptEncryption: false))
    #expect(stub.writes().isEmpty)
    #expect(lines.contains { $0.contains("a new build is needed") })
  }

  @Test func appStoreStatusReportsBuildsAndWhatIsMissingWithoutContactValues() async throws {
    let build = ["id": "B7", "type": "builds",
                 "attributes": ["version": "42", "processingState": "VALID", "uploadedDate": "2026-11-23T10:00:00Z"],
                 "relationships": ["preReleaseVersion": ["data": ["id": "P1", "type": "preReleaseVersions"]]]] as [String: Any]
    let stub = Stub([
      "GET /v1/apps?filter[bundleId]=dev.v57.app&limit=200": (200, ["data": [attributes("A1", ["name": "App", "sku": "app", "bundleId": "dev.v57.app"])]]),
      "GET /v1/builds?filter[app]=A1&sort=-uploadedDate&limit=10&include=preReleaseVersion":
        (200, ["data": [build], "included": [attributes("P1", ["version": "1.0", "platform": "IOS"])]]),
      "GET /v1/apps/A1/appStoreVersions?filter[platform]=IOS&limit=20&include=build": (200, ["data": [
        attributes("V1", ["versionString": "1.0", "appVersionState": "PREPARE_FOR_SUBMISSION"]),
      ]]),
      "GET /v1/appStoreVersions/V1/appStoreVersionLocalizations?limit=50": (200, ["data": [
        attributes("L1", ["locale": "en-US", "description": "Text", "keywords": "a,b", "supportUrl": "https://x"]),
      ]]),
      "GET /v1/appStoreVersionLocalizations/L1/appScreenshotSets?limit=50": (200, ["data": [
        attributes("S1", ["screenshotDisplayType": "APP_IPHONE_67"]),
      ]]),
      "GET /v1/appScreenshotSets/S1/appScreenshots?limit=1": (200, ["data": [["id": "x"]], "meta": ["paging": ["total": 4]]]),
      "GET /v1/appStoreVersions/V1/appStoreReviewDetail": (200, ["data": attributes("R1", [
        "contactFirstName": "Maya", "contactLastName": "Doe", "contactPhone": "", "contactEmail": "maya@example.com",
      ])]),
      "GET /v1/apps/A1/appInfos": (200, ["data": [attributes("I1", ["state": "PREPARE_FOR_SUBMISSION"])]]),
      "GET /v1/appInfos/I1/appInfoLocalizations?limit=50": (200, ["data": [attributes("IL1", ["locale": "en-US", "name": "App"])]]),
    ])
    let api = AppStoreConnectAPI(keyID: "K", issuerID: "I", privateKey: P256.Signing.PrivateKey(), send: stub.send)
    let status = try await AppStoreStatus.read(api: api, bundleID: "dev.v57.app", platform: "ios", version: "1.0")
    let builds = status["builds"] as? [[String: Any]] ?? []
    #expect(builds.first?["build"] as? String == "42" && builds.first?["version"] as? String == "1.0")
    #expect(builds.first?["processingState"] as? String == "VALID" && builds.first?["platform"] as? String == "IOS")
    let selected = status["selected"] as? [String: Any]
    #expect(selected?["build"] is NSNull)
    let locales = selected?["locales"] as? [[String: Any]]
    #expect((locales?.first?["screenshots"] as? [String: Int])?["APP_IPHONE_67"] == 4)
    let missing = status["missing"] as? [String] ?? []
    #expect(missing.contains("No build attached to 1.0"))
    #expect(missing.contains("App Review contact: contactPhone"))
    #expect(missing.contains("Primary category") && missing.contains("Age rating") && missing.contains("Copyright"))
    #expect(missing.contains("en-US: privacy policy URL"))
    let text = String(describing: status)
    #expect(!text.contains("maya@example.com") && !text.contains("Maya"))
    #expect(stub.writes().isEmpty)
  }

  nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
  }

  @Test func appStoreConnectSendsOnlyTheChangesAndCreatesMissingLocales() async throws {
    let stub = appStoreStub()
    let changes = [
      StoreChange(field: .name, title: "", locale: "en-US", liveLocale: "en-US", new: "Dev"),
      StoreChange(field: .keywords, title: "", locale: "en-US", liveLocale: "en-US", new: "a\nb\nc"),
      StoreChange(field: .description, title: "", locale: "de-DE", liveLocale: "de-DE", new: "Beschreibung"),
      StoreChange(field: .category, title: "", new: "DEVELOPER_TOOLS"),
      StoreChange(field: .copyright, title: "", new: "2026 Me"),
      StoreChange(field: .reviewNotes, title: "", new: "Notes"),
      StoreChange(field: .testers, title: "", locale: "en-US", liveLocale: "en-US", new: "Try it"),
    ]
    try await appStore(stub).publish(changes, version: "1.2") { _ in }
    let writes = Dictionary(stub.writes().map { ($0.line, $0.body) }, uniquingKeysWith: { first, _ in first })
    #expect(writes.count == 7)
    let attribute = { (line: String, key: String) in
      ((writes[line]?["data"] as? [String: Any])?["attributes"] as? [String: Any])?[key] as? String
    }
    #expect(attribute("PATCH /v1/appInfoLocalizations/IL1", "name") == "Dev")
    #expect(attribute("PATCH /v1/appStoreVersionLocalizations/VL1", "keywords") == "a,b,c")
    #expect(attribute("POST /v1/appStoreVersionLocalizations", "locale") == "de-DE")
    #expect(attribute("POST /v1/appStoreVersionLocalizations", "description") == "Beschreibung")
    #expect(attribute("PATCH /v1/appStoreVersions/V2", "copyright") == "2026 Me")
    #expect(attribute("PATCH /v1/appStoreReviewDetails/R1", "notes") == "Notes")
    #expect(attribute("PATCH /v1/betaBuildLocalizations/BL1", "whatsNew") == "Try it")
    let category = ((writes["PATCH /v1/appInfos/I1"]?["data"] as? [String: Any])?["relationships"] as? [String: Any])?["primaryCategory"] as? [String: Any]
    #expect((category?["data"] as? [String: Any])?["id"] as? String == "DEVELOPER_TOOLS")
  }

  @Test func gitHubFindsADraftReleaseAndSendsTopicsWhole() async throws {
    let stub = Stub([
      "GET /repos/v57/Dev": (200, ["description": "Old", "homepage": "https://old"]),
      "GET /repos/v57/Dev/topics": (200, ["names": ["swift", "xcode"]]),
      "GET /repos/v57/Dev/releases?per_page=30": (200, [
        ["id": 7, "tag_name": "v1.2.0", "draft": true, "body": "Old notes"] as [String: Any],
      ]),
      "PATCH /repos/v57/Dev": (200, [:]),
      "PUT /repos/v57/Dev/topics": (200, [:]),
      "PATCH /repos/v57/Dev/releases/7": (200, [:]),
    ])
    let service = GitHubStoreText(repository: "v57/Dev", token: "t", send: stub.send)
    let live = try await service.fetch(version: "1.2.0")
    #expect(live.texts[.init(field: .changelog, locale: nil)] == "Old notes")
    #expect(live.texts[.init(field: .keywords, locale: nil)] == "swift\nxcode")
    #expect(live.summary.contains("draft"))

    try await service.publish([
      StoreChange(field: .subtitle, title: "", new: "New"),
      StoreChange(field: .keywords, title: "", new: "swift\nmacos"),
      StoreChange(field: .changelog, title: "", new: "Notes"),
    ], version: "1.2.0") { _ in }
    let writes = Dictionary(stub.writes().map { ($0.line, $0.body) }, uniquingKeysWith: { first, _ in first })
    #expect(writes["PATCH /repos/v57/Dev"]?["description"] as? String == "New")
    #expect(writes["PUT /repos/v57/Dev/topics"]?["names"] as? [String] == ["swift", "macos"])
    #expect(writes["PATCH /repos/v57/Dev/releases/7"]?["body"] as? String == "Notes")
  }

  @Test func gitHubTopicsCompareWithoutOrderOrCase() {
    #expect(StoreDestination.github.isSame("Swift\nDev Tools", "dev-tools\nswift", field: .keywords))
    #expect(!StoreDestination.appStore.isSame("a\nb", "b\na", field: .keywords))
  }

  @Test func aMissingReleaseIsReadOnlyOnGitHub() async throws {
    let stub = Stub([
      "GET /repos/v57/Dev": (200, ["description": "Old"]),
      "GET /repos/v57/Dev/topics": (200, ["names": []]),
      "GET /repos/v57/Dev/releases?per_page=30": (200, [Any]()),
    ])
    let live = try await GitHubStoreText(repository: "v57/Dev", token: "t", send: stub.send).fetch(version: "2.0")
    #expect(live.readOnly[.changelog]?.contains("v2.0") == true)
  }

  private func playKey() throws -> Data {
    try JSONSerialization.data(withJSONObject: ["client_email": "a@b", "private_key": "pem", "token_uri": "https://oauth2.googleapis.com/token"])
  }

  @Test func googlePlayMergesListingsCommitsOnceAndLeavesNoEditFromARead() async throws {
    let base = "/androidpublisher/v3/applications/dev.v57.app/edits"
    let stub = Stub([
      "POST /token": (200, ["access_token": "T"]),
      "POST \(base)": (200, ["id": "E"]),
      "DELETE \(base)/E": (200, [:]),
      "GET \(base)/E/listings": (200, ["listings": [["language": "en-US", "title": "Old", "fullDescription": "Long"]]]),
      "GET \(base)/E/details": (200, ["contactWebsite": "https://old", "defaultLanguage": "en-US"]),
      "GET \(base)/E/tracks/production": (200, ["track": "production", "releases": [
        ["name": "12 (1.2.0)", "releaseNotes": [["language": "en-US", "text": "Old notes"]]] as [String: Any],
      ]]),
      "GET \(base)/E/tracks/internal": (200, ["track": "internal", "releases": [[String: Any]]()]),
      "GET \(base)/E/listings/en-US": (200, ["language": "en-US", "title": "Old", "fullDescription": "Long"]),
      "PUT \(base)/E/listings/en-US": (200, [:]),
      "PUT \(base)/E/tracks/production": (200, [:]),
      "POST \(base)/E:commit?changesInReviewBehavior=ERROR_IF_IN_REVIEW": (200, [:]),
    ])
    var service = try GooglePlayStoreText(package: "dev.v57.app", serviceAccount: try playKey(), testTrack: "internal")
    service.send = stub.send
    service.sign = { _, _ in Data([1, 2, 3]) }

    let live = try await service.fetch(version: "1.2.0")
    #expect(live.texts[.init(field: .name, locale: "en-US")] == "Old")
    #expect(live.texts[.init(field: .changelog, locale: "en-US")] == "Old notes")
    #expect(live.readOnly[.testers] != nil)
    #expect(stub.sent.last?.line == "DELETE \(base)/E")

    stub.sent = []
    try await service.publish([
      StoreChange(field: .name, title: "", locale: "en-US", liveLocale: "en-US", new: "Dev"),
      StoreChange(field: .changelog, title: "", locale: "en-US", liveLocale: "en-US", new: "Notes"),
    ], version: "1.2.0") { _ in }
    let writes = Dictionary(stub.writes().map { ($0.line, $0.body) }, uniquingKeysWith: { first, _ in first })
    let listing = writes["PUT \(base)/E/listings/en-US"]
    #expect(listing?["title"] as? String == "Dev")
    // A listing is replaced whole, so the rest of it goes along.
    #expect(listing?["fullDescription"] as? String == "Long")
    let release = (writes["PUT \(base)/E/tracks/production"]?["releases"] as? [[String: Any]])?.first
    #expect((release?["releaseNotes"] as? [[String: String]])?.first?["text"] == "Notes")
    #expect(stub.sent.last?.line == "POST \(base)/E:commit?changesInReviewBehavior=ERROR_IF_IN_REVIEW")
  }

  @Test func googlePlayDropsItsEditWhenAPublishFails() async throws {
    let base = "/androidpublisher/v3/applications/dev.v57.app/edits"
    let stub = Stub([
      "POST /token": (200, ["access_token": "T"]),
      "POST \(base)": (200, ["id": "E"]),
      "DELETE \(base)/E": (200, [:]),
      "PUT \(base)/E/listings/en-US": (500, ["error": ["message": "Nope"]]),
    ])
    var service = try GooglePlayStoreText(package: "dev.v57.app", serviceAccount: try playKey(), testTrack: "internal")
    service.send = stub.send
    service.sign = { _, _ in Data([1]) }
    await #expect(throws: StoreTextError.self) {
      try await service.publish(
        [StoreChange(field: .name, title: "", locale: "en-US", liveLocale: "en-US", new: "Dev")], version: nil) { _ in }
    }
    #expect(stub.sent.last?.line == "DELETE \(base)/E")
    #expect(!stub.sent.contains { $0.line.contains(":commit") })
  }

  @Test func theMicrosoftStoreSavesOnASubmissionAndNeverCommits() async throws {
    let base = "/v1.0/my/applications/9N"
    let submission: [String: Any] = [
      "id": "S1", "notesForCertification": "Old",
      "listings": ["en-us": ["baseListing": [
        "title": "Old", "description": "Long", "keywords": ["a"], "images": [["fileName": "x.png"]],
      ] as [String: Any]]],
    ]
    let stub = Stub([
      "POST /tenant/oauth2/token": (200, ["access_token": "T"]),
      "GET \(base)": (200, ["lastPublishedApplicationSubmission": ["id": "S0"]]),
      "GET \(base)/submissions/S0": (200, submission),
      "POST \(base)/submissions": (200, submission),
      "PUT \(base)/submissions/S1": (200, submission),
    ])
    let service = MicrosoftStoreText(appID: "9N", tenant: "tenant", client: "c", secret: "s", send: stub.send)
    let live = try await service.fetch(version: nil)
    #expect(live.locales == ["en-us"])
    #expect(live.texts[.init(field: .keywords, locale: "en-us")] == "a")
    #expect(live.texts[.init(field: .reviewNotes, locale: nil)] == "Old")

    try await service.publish([
      StoreChange(field: .description, title: "", locale: "en-US", liveLocale: "en-us", new: "New"),
      StoreChange(field: .keywords, title: "", locale: "en-US", liveLocale: "en-us", new: "a\nb"),
      StoreChange(field: .reviewNotes, title: "", new: "Notes"),
    ], version: nil) { _ in }
    let put = stub.writes().first { $0.line == "PUT \(base)/submissions/S1" }?.body
    #expect(put?["notesForCertification"] as? String == "Notes")
    let listing = ((put?["listings"] as? [String: Any])?["en-us"] as? [String: Any])?["baseListing"] as? [String: Any]
    #expect(listing?["description"] as? String == "New")
    #expect(listing?["keywords"] as? [String] == ["a", "b"])
    // What Dev doesn't edit goes back untouched.
    #expect(listing?["images"] != nil)
    #expect(!stub.sent.contains { $0.line.contains("/commit") })
  }

  // MARK: Answers: age rating, App Privacy, the review contact

  @Test func answersAreSortedJSONFilesAndTheReviewContactStaysPrivate() throws {
    let root = try project()
    let texts = StoreTexts(root: root)
    try texts.write(#"{"violenceRealistic": "NONE", "unrestrictedWebAccess": false, "notes": "Nothing to rate"}"#,
                    at: StoreAddress(field: .ageRating))
    let rating = file(root, "private/en-US/age-rating.json") ?? ""
    #expect(rating.hasSuffix("}\n"))
    let keys = ["notes", "unrestrictedWebAccess", "violenceRealistic"].map { rating.range(of: "\"\($0)\"")?.lowerBound }
    #expect(keys.allSatisfy { $0 != nil })
    #expect(keys.compactMap { $0 } == keys.compactMap { $0 }.sorted())

    try texts.setReady(true, field: .ageRating)
    #expect(file(root, "en-US/age-rating.json") != nil)

    try texts.write(#"{"firstName": "Ann", "signInRequired": true}"#, at: StoreAddress(field: .reviewContact), ready: true)
    try texts.write("~/Movies/Review.mov", at: StoreAddress(field: .reviewAttachment), ready: true)
    #expect(file(root, "private/en-US/review-contact.json") != nil)
    #expect(file(root, "en-US/review-contact.json") == nil)
    #expect(file(root, "private/en-US/review-attachment.txt") == "~/Movies/Review.mov\n")
    #expect(throws: StoreTextError.self) { try texts.setReady(true, field: .reviewContact) }
    #expect(texts.privateFileCount() == 2)
    #expect(StoreVaultMirror.isMirrored("en-US/review-contact.json"))
    #expect(StoreVaultMirror.isMirrored("en-US/age-rating.json"))
    #expect(!StoreVaultMirror.isMirrored("en-US/other.json"))
  }

  @Test func answersRefuseWhatIsntAnAnswerAndAnyCredential() throws {
    let texts = StoreTexts(root: try project())
    let rating = StoreAddress(field: .ageRating)
    #expect(throws: StoreTextError.self) { try texts.write(#"{"violenceRealistic": "SOMETIMES"}"#, at: rating) }
    #expect(throws: StoreTextError.self) { try texts.write(#"{"violence": "NONE"}"#, at: rating) }
    #expect(throws: StoreTextError.self) { try texts.write(#"{"unrestrictedWebAccess": 1}"#, at: rating) }
    #expect(throws: StoreTextError.self) { try texts.write("not json", at: rating) }
    let contact = StoreAddress(field: .reviewContact)
    #expect(throws: StoreTextError.self) { try texts.write(#"{"demoAccountPassword": "hunter2"}"#, at: contact) }
    #expect(throws: StoreTextError.self) { try texts.write(#"{"password": "hunter2"}"#, at: contact) }
    #expect(throws: StoreTextError.self) { try texts.write(#"{"username": "demo"}"#, at: contact) }
    let privacy = StoreAddress(field: .appPrivacy)
    #expect(throws: StoreTextError.self) {
      try texts.write(#"{"collectsData": true, "dataTypes": [{"type": "shoe-size"}]}"#, at: privacy)
    }
    #expect(throws: StoreTextError.self) {
      try texts.write(#"{"dataTypes": [{"type": "crash-data", "purposes": ["fun"]}]}"#, at: privacy)
    }
    #expect(texts.entry(rating) == nil)
    #expect(texts.entry(contact) == nil)
  }

  @Test func appPrivacyIsAChecklistNeverAPublish() throws {
    let texts = StoreTexts(root: try project())
    var privacy = StoreAppPrivacy()
    privacy.collectsData = true
    privacy.dataTypes = [.init(type: .crashData, purposes: [.appFunctionality, .analytics], linkedToUser: false)]
    try texts.write(privacy.json, at: StoreAddress(field: .appPrivacy))
    let read = try StoreStructured.object(texts.entry(StoreAddress(field: .appPrivacy))?.text ?? "", field: .appPrivacy)
    #expect(StoreAppPrivacy(read) == StoreAppPrivacy(try StoreStructured.object(privacy.json, field: .appPrivacy)))
    let checklist = StoreStructured.copyText(privacy.json, field: .appPrivacy)
    #expect(checklist.contains("Diagnostics ▸ Crash Data"))
    #expect(checklist.contains("Used for tracking: No"))

    let plan = texts.publishPlan(destination: .appStore, live: StoreLive(), version: nil)
    #expect(!plan.changes.contains { $0.field == .appPrivacy })
    #expect(plan.manual.map(\.field) == [.appPrivacy])

    var none = StoreAppPrivacy()
    none.collectsData = false
    #expect(StoreStructured.summary(none.json, field: .appPrivacy) == "Data Not Collected")
  }

  @Test func anAgeRatingPublishesOnlyWhatItAnswersDifferently() throws {
    let texts = StoreTexts(root: try project())
    try texts.write(#"{"violenceRealistic": "NONE", "unrestrictedWebAccess": true, "notes": "Web Sessions"}"#,
                    at: StoreAddress(field: .ageRating))
    var live = StoreLive()
    // App Store Connect answers every question; the file's open ones don't count.
    live.texts[.init(field: .ageRating)] = #"{"violenceRealistic": "NONE", "unrestrictedWebAccess": true, "contests": "NONE"}"#
    #expect(texts.publishPlan(destination: .appStore, live: live, version: nil).changes.isEmpty)

    live.texts[.init(field: .ageRating)] = #"{"violenceRealistic": "NONE", "unrestrictedWebAccess": false}"#
    let change = texts.publishPlan(destination: .appStore, live: live, version: nil).changes.first { $0.field == .ageRating }
    // Dev's notes stay home.
    #expect(change?.new.contains("notes") == false)
    #expect(change?.new.contains("unrestrictedWebAccess") == true)
  }

  @Test func appStoreConnectReadsAndSendsTheNewFieldsWithoutCredentials() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/appInfos/I1/secondaryCategory"] = (200, ["data": ["id": "PRODUCTIVITY"]])
    stub.answers["GET /v1/appInfos/I1/ageRatingDeclaration"] = (200, ["data": attributes("AR1", [
      "violenceRealistic": "NONE", "unrestrictedWebAccess": false, "gamblingAndContests": false, "kidsAgeBand": NSNull(),
    ])])
    stub.answers["GET /v1/appStoreVersions/V2/appStoreReviewDetail"] = (200, ["data": attributes("R1", [
      "notes": "Old notes for review", "contactFirstName": "Ann", "contactEmail": "ann@example.com",
      "demoAccountRequired": true, "demoAccountName": "demo", "demoAccountPassword": "hunter2",
    ])])
    stub.answers["PATCH /v1/ageRatingDeclarations/AR1"] = (200, ["data": []])
    let service = appStore(stub)
    let live = try await service.fetch(version: "1.2")
    #expect(live.texts[.init(field: .secondaryCategory)] == "PRODUCTIVITY")
    let rating = try StoreStructured.object(live.texts[.init(field: .ageRating)] ?? "", field: .ageRating)
    #expect(rating["violenceRealistic"] as? String == "NONE")
    #expect(rating["gamblingAndContests"] == nil)
    let contact = live.texts[.init(field: .reviewContact)] ?? ""
    #expect(contact.contains("Ann"))
    #expect(!contact.contains("hunter2"))
    #expect(!contact.contains("demo\""))

    stub.sent = []
    let sentContact = StoreStructured.sentForm(
      #"{"firstName": "Bo", "lastName": "Lee", "email": "bo@example.com", "phone": "+1 555 0100", "signInRequired": true}"#,
      field: .reviewContact)
    try await service.publish([
      StoreChange(field: .category, title: "", new: "DEVELOPER_TOOLS"),
      StoreChange(field: .secondaryCategory, title: "", new: "PRODUCTIVITY"),
      StoreChange(field: .ageRating, title: "", new: #"{"unrestrictedWebAccess": true, "violenceRealistic": "NONE"}"#),
      StoreChange(field: .reviewNotes, title: "", new: "Notes"),
      StoreChange(field: .reviewContact, title: "", new: sentContact),
    ], version: "1.2") { _ in }
    let writes = Dictionary(stub.writes().map { ($0.line, $0.body) }, uniquingKeysWith: { first, _ in first })
    #expect(writes.count == 3)
    let relationships = (writes["PATCH /v1/appInfos/I1"]?["data"] as? [String: Any])?["relationships"] as? [String: Any]
    #expect(((relationships?["secondaryCategory"] as? [String: Any])?["data"] as? [String: Any])?["id"] as? String == "PRODUCTIVITY")
    #expect(((relationships?["primaryCategory"] as? [String: Any])?["data"] as? [String: Any])?["id"] as? String == "DEVELOPER_TOOLS")
    let ratingSent = (writes["PATCH /v1/ageRatingDeclarations/AR1"]?["data"] as? [String: Any])?["attributes"] as? [String: Any]
    #expect(ratingSent?["unrestrictedWebAccess"] as? Bool == true)
    #expect(ratingSent?.count == 2)
    let review = (writes["PATCH /v1/appStoreReviewDetails/R1"]?["data"] as? [String: Any])?["attributes"] as? [String: Any]
    #expect(review?["notes"] as? String == "Notes")
    #expect(review?["contactLastName"] as? String == "Lee")
    #expect(review?["contactPhone"] as? String == "+1 555 0100")
    #expect(review?["demoAccountRequired"] as? Bool == true)
    #expect(review?.keys.contains { $0.hasPrefix("demoAccountName") || $0.hasPrefix("demoAccountPassword") } == false)
  }

  @Test func aReviewContactCantChangeOnALiveVersion() async throws {
    let stub = appStoreStub()
    stub.answers["GET /v1/builds?filter[app]=A1&filter[preReleaseVersion.version]=1.1&sort=-uploadedDate&limit=1"] = (200, ["data": []])
    let live = try await appStore(stub).fetch(version: "1.1")
    #expect(live.readOnly[.reviewContact] != nil)
    #expect(live.readOnly[.ageRating] == nil)
  }

  // MARK: Credentials

  @Test func noCredentialsMeansAClearMessageAndNoRequest() {
    #expect(StoreCredentials.missing(.appStore, config: nil, accountID: "none")?.contains("release.env") == true)
    #expect(StoreCredentials.missing(.appStore, config: ReleaseConfig(), accountID: "none")?.contains("API key") == true)
    #expect(StoreCredentials.missing(.github, config: ReleaseConfig(), accountID: "none")?.contains("GITHUB_REPO") == true)
    #expect(StoreCredentials.missing(.googlePlay, config: ReleaseConfig(), accountID: "none")?.contains("service account") == true)
    #expect(StoreCredentials.missing(.microsoftStore, config: ReleaseConfig(), accountID: "none")?.contains("Store ID") == true)
  }

  @Test func storeJSONReadsWithMissingKeysAndNeverHoldsCredentialKeys() throws {
    let settings = try JSONDecoder().decode(StoreSettings.self, from: Data("{}".utf8))
    #expect(settings.baseLocale == "en-US")
    #expect(settings.used == StoreDestination.allCases)
    let root = try project()
    try StoreTexts(root: root).save(settings)
    let saved = file(root, "store.json") ?? ""
    #expect(!saved.lowercased().contains("key"))
    #expect(!saved.lowercased().contains("secret"))
  }

  @Test func theAppInformationBeingPreparedTakesTheChanges() {
    func info(_ id: String, _ state: String) -> [String: Any] { ["id": id, "attributes": ["state": state]] }
    // Hub: visionOS 1.0 waits for release while 1.1 is prepared, and the waiting one came first.
    let hub = [info("live", "READY_FOR_DISTRIBUTION"), info("visionos", "PENDING_RELEASE"), info("next", "PREPARE_FOR_SUBMISSION")]
    #expect(AppStoreConnectAPI.editableAppInfo(hub)?["id"] as? String == "next")
    let rejected = [info("live", "READY_FOR_DISTRIBUTION"), info("next", "REJECTED")]
    #expect(AppStoreConnectAPI.editableAppInfo(rejected)?["id"] as? String == "next")
    #expect(AppStoreConnectAPI.editableAppInfo([info("live", "READY_FOR_DISTRIBUTION")])?["id"] as? String == "live")
  }
}
