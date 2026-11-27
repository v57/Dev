//
//  MCPServer.swift
//  Dev
//

import DevDesktop
import DevScreenshots
import DevScreenshotsCapture
import Foundation
import PlatformBroadcast

/// Dev's MCP server: `Dev.app/Contents/MacOS/Dev --mcp` speaks the Model
/// Context Protocol over stdin/stdout (one JSON-RPC message per line), so an
/// agent can set up how a project's screenshots are framed and its CI:
///
///   claude mcp add dev -- /Applications/Dev.app/Contents/MacOS/Dev --mcp
///
/// Reading and editing files (`.dev/screenshots.json`, workflows) and rendering screenshots
/// happen in this process. Starting a run is asked of the open app, which owns
/// the runs, the VMs and the reader's confirmation. Every tool checks the
/// permission set for it in Settings ▸ Agents.
nonisolated enum MCPServer {
  static func run() -> Never {
    let queue = DispatchQueue(label: "dev.mcp")
    Thread.detachNewThread {
      while let line = readLine(strippingNewline: true) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        queue.sync { handle(line) }
      }
      exit(0)
    }
    // Distributed notifications (the app's replies) arrive on the main run loop.
    RunLoop.main.run()
    exit(0)
  }

  // MARK: - JSON-RPC

  private static func handle(_ line: String) {
    guard let data = line.data(using: .utf8),
          let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = message["method"] as? String
    else {
      send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
      return
    }
    let id = message["id"]
    let params = message["params"] as? [String: Any] ?? [:]
    guard id != nil else { return }  // a notification: nothing to answer
    switch method {
    case "initialize":
      if let client = (params["clientInfo"] as? [String: Any])?["name"] as? String {
        UserDefaults.standard.set(client, forKey: AgentPermissions.lastClientKey)
      }
      UserDefaults.standard.set(Date(), forKey: AgentPermissions.lastSeenKey)
      reply(id, [
        "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
        "capabilities": ["tools": ["listChanged": false]],
        "serverInfo": ["name": "dev", "title": "Dev", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"],
        "instructions": "Dev is a macOS developer toolbox. Use list_projects first, then read or change how a project's App Store screenshots are framed (the framing section and scene captions of .dev/screenshots.json, whose scenes say how the app opens each screen) and its CI workflows (.dev/workflows), and its store and release text (.dev/store: name, subtitle, description, keywords, URLs, categories, per-version changelog and message to testers, with a base text, an override per destination and a text per locale; plus answers as JSON: the age rating questionnaire, App Privacy, and the App Review contact with whether a sign-in is needed). New store text is a draft kept out of git until marked ready; review notes, the review contact and attachment, and messages to testers always stay private. Demo account credentials never go in .dev/store. Importing from and publishing to a store is the reader's, in the app. Captions are keys of the project's Screenshots.xcstrings, translated in Dev's Localization tool. Build numbers are the git commit count.",
      ])
    case "ping":
      reply(id, [:])
    case "tools/list":
      reply(id, ["tools": tools])
    case "tools/call":
      UserDefaults.standard.set(Date(), forKey: AgentPermissions.lastSeenKey)
      let name = params["name"] as? String ?? ""
      let arguments = params["arguments"] as? [String: Any] ?? [:]
      do {
        let result = try call(name, arguments)
        reply(id, ["content": [["type": "text", "text": text(result)]]])
      } catch {
        reply(id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
      }
    default:
      send(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": -32601, "message": "Unknown method \(method)"]])
    }
  }

  private static func reply(_ id: Any?, _ result: [String: Any]) {
    send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
  }

  private static func send(_ object: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
  }

  private static func text(_ value: Any) -> String {
    if let string = value as? String { return string }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return "\(value)" }
    return String(decoding: data, as: UTF8.self)
  }

  struct ToolError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  // MARK: - Tools

  private static let projectArg: [String: Any] = ["type": "string", "description": "The project's name or folder path (see list_projects)"]

  private static let storeFieldArg: [String: Any] = [
    "type": "string", "enum": StoreField.allCases.map(\.rawValue), "description": "Which text",
  ]

  private static var tools: [[String: Any]] {
    func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
      ["name": name, "description": description,
       "inputSchema": ["type": "object", "properties": properties, "required": required]]
    }
    return [
      tool("list_projects", "The projects in Dev's sidebar, with their screenshot scenes, whether they are framed, and which workflows."),
      tool("get_screenshot_framing", "How a project's App Store screenshots are framed (the framing section of .dev/screenshots.json, or the defaults when it has none), its scenes with their captions and backgrounds, and the captured locales.",
           ["project": projectArg], required: ["project"]),
      tool("set_screenshot_framing", "Changes how a project's screenshots are framed; the scenes' launch arguments stay as they are. framing: {platform mac|iphone|ipad|duo, width, height (an App Store size), background #RRGGBB, backgrounds {scene id: #RRGGBB}, caption {catalog, fontSize, color, bold, maxLines, top}, window {scale 0.5–1, shadow, align bottom|center, cornerRadius}}, every key optional, replacing the section. captions: {scene id: caption key in the development language, or null to remove}. New captions are added to the catalog for translation.",
           ["project": projectArg, "framing": ["type": "object"], "captions": ["type": "object"]], required: ["project"]),
      tool("render_screenshots", "Frames the latest captured screenshots and reports what it rendered and which captions do not fit.",
           ["project": projectArg], required: ["project"]),
      tool("list_screenshots", "A project's captured and framed screenshots, per locale and device, with file paths and whether each scene needs a new capture.",
           ["project": projectArg], required: ["project"]),
      tool("list_workflows", "A project's CI workflows: names, triggers and steps.",
           ["project": projectArg], required: ["project"]),
      tool("set_workflow", "Creates or replaces a workflow (.dev/workflows/<id>.json). Fields: id, name, trigger {branch, tag, daily HH:MM}, steps [{id, name, kind release|screenshots|command, releaseStep check|build|test|screenshots|archive|direct|bundle|github|appstore|googleplay|msstore, platform macos|ios|windows|linux|android (release steps; empty is release.env's PLATFORM), command, runner mac|vm:<UTM name> (commands, and release steps for windows and linux), parallel}], continueOnFailure. archive packages each platform (.xcarchive + .dmg/.zip on macOS, .xcarchive on iOS, .zip on Windows, .tar.gz on Linux); bundle makes the run's result archive (every platform's files + manifest.json). Needs the run permission too, and a saved workflow starts on its trigger or through run_workflow only once the reader approves it in Dev.",
           ["project": projectArg, "workflow": ["type": "object"]], required: ["project", "workflow"]),
      tool("delete_workflow", "Deletes a workflow file.",
           ["project": projectArg, "workflow": ["type": "string", "description": "The workflow id"]], required: ["project", "workflow"]),
      tool("run_workflow", "Asks the open Dev app to run a workflow. Publishing steps still follow the reader's permission.",
           ["project": projectArg, "workflow": ["type": "string", "description": "The workflow id"],
            "version": ["type": "string", "description": "Marketing version; empty reads the project's"]],
           required: ["project", "workflow"]),
      tool("get_store_text", "A project's store and release text (.dev/store): settings, versions, the base texts as written (base), and every field as each chosen destination (appstore, github, googleplay, msstore) shows it in each locale, with its origin (override, locale, base-override, base, missing), whether it's private, and its length against that destination's limit. Give field and version to narrow it; version selects the per-version fields (changelog, testers).",
           ["project": projectArg, "field": storeFieldArg, "version": ["type": "string", "description": "A version, for changelog and testers"]],
           required: ["project"]),
      tool("set_store_text", "Writes one text in .dev/store and answers its length against each destination's limit. Fields: \(StoreField.allCases.map(\.rawValue).joined(separator: ", ")). Without destination it's the base text; with one (appstore, github, googleplay, msstore) it's that destination's override. Without locale it's the base language. version is required for changelog and testers. An empty text removes the file. ready: true puts it in the repository (public once pushed), false keeps it a draft in private/; left out, an existing text stays where it is and a new one starts as a draft. review-notes, review-contact, review-attachment (a file path on this Mac) and testers always stay private. Never put credentials or demo passwords here. age-rating, app-privacy and review-contact are JSON objects: give value (an object) instead of text; the whole object replaces the file. \(StoreStructured.format(.ageRating)) \(StoreStructured.format(.appPrivacy)) \(StoreStructured.format(.reviewContact))",
           ["project": projectArg, "field": storeFieldArg, "text": ["type": "string"],
            "value": ["type": "object", "description": "For age-rating, app-privacy and review-contact: the answers"],
            "destination": ["type": "string", "description": "appstore, github, googleplay or msstore; empty for the base text"],
            "locale": ["type": "string"], "version": ["type": "string"], "ready": ["type": "boolean"]],
           required: ["project", "field"]),
      tool("set_store_settings", "Changes .dev/store/store.json; give only what changes. baseLocale, locales (the other languages), destinations (appstore, github, googleplay, msstore; empty means all), bundleID.",
           ["project": projectArg, "baseLocale": ["type": "string"], "locales": ["type": "array", "items": ["type": "string"]],
            "destinations": ["type": "array", "items": ["type": "string"]], "bundleID": ["type": "string"]],
           required: ["project"]),
      tool("draft_store_changelog", "The commits since the last tag as a first draft of a version's changelog, and the version to suggest next. Reads git; writes nothing: edit it, then set_store_text.",
           ["project": projectArg], required: ["project"]),
      tool("get_runs", "A project's recent workflow runs, newest first, with each step's state, the end of its log, and the files the run made (artifacts: path, kind, platform, size).",
           ["project": projectArg], required: ["project"]),
      tool("get_app_store_status", "Where the project's app stands in App Store Connect (GET requests with the App Store Connect key only): its record, its versions on the platform with the build each has, its ten newest builds (build number, marketing version, processing state, export compliance), the selected version's text and screenshot counts per locale and whether its App Review contact is complete (never the values), its category, age rating, content rights and price, and a list of what's still missing before it can be submitted. App Privacy has no API.",
           ["project": projectArg, "platform": ["type": "string", "description": "ios or macos; empty is release.env's APP_STORE_PLATFORM, else ios"],
            "version": ["type": "string", "description": "The version to check; empty is the one in preparation"]],
           required: ["project"]),
      tool("attach_app_store_build", "Attaches a build App Store Connect has processed to the version it belongs to (making the version when the app has none). It doesn't wait: a build still processing fails, try again later. Never submits for review. Needs the publish permission.",
           ["project": projectArg, "version": ["type": "string", "description": "The marketing version, e.g. 1.0"],
            "build": ["type": "string", "description": "The build number"],
            "platform": ["type": "string", "description": "ios or macos; empty is release.env's APP_STORE_PLATFORM, else ios"]],
           required: ["project", "version", "build"]),
      tool("upload_app_store_screenshots", "Uploads the project's framed screenshots (the first appearance, at most ten per display type and locale) to its version in preparation in App Store Connect, one screenshot set per display type: the Mac's for macos; the iPhone's, the iPad's and the iPhone Duo's for ios. replace (default true) deletes the set's current screenshots first, and the sets of smaller displays of the same device (an older version's 6.1-inch iPhone set beside the 6.9-inch one), which the store would show instead. Never submits for review. Needs the publish permission.",
           ["project": projectArg,
            "platform": ["type": "string", "description": "ios or macos; empty is release.env's APP_STORE_PLATFORM, else ios"],
            "devices": ["type": "array", "items": ["type": "string"], "description": "Only these kinds: mac, iphone, ipad, duo; empty for all"],
            "replace": ["type": "boolean"]],
           required: ["project"]),
      tool("set_app_store_submission_info", "Answers what App Store Connect asks before a submission that Store Text doesn't hold: the content rights declaration (thirdPartyContent), a free price when the app has none (free: true; an existing price stays), and the export compliance of the build attached to the version in preparation on the platform (usesNonExemptEncryption; a build that already answers keeps it). Leave out what shouldn't change. App Privacy has no API. Never submits for review. Needs the publish permission.",
           ["project": projectArg,
            "platform": ["type": "string", "description": "ios, macos, tvos or visionos; empty is release.env's APP_STORE_PLATFORM, else ios"],
            "version": ["type": "string", "description": "The version whose build gets the export compliance answer; empty is the one in preparation"],
            "thirdPartyContent": ["type": "boolean"], "free": ["type": "boolean"], "usesNonExemptEncryption": ["type": "boolean"]],
           required: ["project"]),
      tool("publish_store_text", "Sends the project's store text to App Store Connect, as Store Text's Publish does: only what differs from what's live, never clearing a field, never submitting for review. fields limits it to those fields (e.g. review-contact, review-notes, age-rating); empty sends every difference. Answers what was sent and what wasn't. Needs the publish permission.",
           ["project": projectArg,
            "platform": ["type": "string", "description": "ios, macos, tvos or visionos; empty is release.env's APP_STORE_PLATFORM, else ios"],
            "version": ["type": "string", "description": "The version; empty is the one in preparation"],
            "fields": ["type": "array", "items": ["type": "string"]]],
           required: ["project"]),
    ]
  }

  static func call(_ name: String, _ arguments: [String: Any]) throws -> Any {
    guard AgentPermissions.isEnabled else { throw ToolError(message: "Agents are turned off in Dev ▸ Settings ▸ Agents.") }
    switch name {
    case "list_projects":
      try require(.read, "read projects")
      return KnownProjects.read().map { entry -> [String: Any] in
        let root = URL(fileURLWithPath: entry.root)
        let config = try? ScreenshotConfig.load(in: root)
        return ["name": entry.name, "root": entry.root,
                "screenshotScenes": config?.scenes.count ?? 0,
                "hasScreenshotFraming": config?.framing != nil,
                "workflows": Workflow.load(in: root).map(\.id)]
      }
    case "get_screenshot_framing":
      try require(.read, "read the screenshot framing")
      let root = try project(arguments)
      let library = ScreenshotLibrary.scan(root)
      guard let config = library.config else {
        throw ToolError(message: library.configError ?? "\(root.lastPathComponent) has no \(ScreenshotConfig.path): its scenes are written there first (see Dev's docs/screenshots.md).")
      }
      let framing = config.framing ?? .starter(for: config.framedPlatform ?? .mac)
      return ["framing": try json(framing),
              "isDefault": config.framing == nil,
              "framedPlatform": (config.framedPlatform?.rawValue as Any?) ?? NSNull(),
              "scenes": config.scenes.map { scene -> [String: Any] in
                ["id": scene.id, "caption": (scene.caption as Any?) ?? NSNull(),
                 "background": framing.background(of: scene.id),
                 "captured": library.shots.contains { $0.name == scene.id }]
              },
              "locales": library.locales]
    case "set_screenshot_framing":
      let root = try project(arguments)
      try require(.edit, "change the screenshot framing of \(root.lastPathComponent)")
      let framing: ScreenshotConfig.Framing? = try arguments["framing"].map { try decode($0) }
      var captions: [String: String?] = [:]
      if let given = arguments["captions"] {
        guard let given = given as? [String: Any] else { throw ToolError(message: "captions is an object of scene id → caption.") }
        let ids = Set((try? ScreenshotConfig.load(in: root))?.scenes.map(\.id) ?? [])
        let unknown = given.keys.filter { !ids.contains($0) }
        guard unknown.isEmpty else {
          throw ToolError(message: "No scene \(unknown.sorted().joined(separator: ", ")). Scenes: \(ids.sorted().joined(separator: ", ")).")
        }
        for (id, value) in given { captions[id] = .some(value as? String) }
      }
      guard framing != nil || !captions.isEmpty else { throw ToolError(message: "Give framing, captions or both.") }
      try ScreenshotsStore.save(framing: framing, captions: captions, in: root, by: AgentPermissions.authorName)
      announce(root)
      AgentPermissions.log("Changed the screenshot framing of \(root.lastPathComponent)")
      return "Saved .dev/screenshots.json. Call render_screenshots to apply it."
    case "render_screenshots":
      let root = try project(arguments)
      try require(.edit, "render the screenshots of \(root.lastPathComponent)")
      let report = ScreenshotProcessor.process(root)
      announce(root)
      AgentPermissions.log("Rendered the screenshots of \(root.lastPathComponent)")
      return ["succeeded": report.succeeded, "rendered": report.rendered,
              "captionsTooLong": report.overflowing, "messages": report.lines]
    case "list_screenshots":
      try require(.read, "read screenshots")
      let root = try project(arguments)
      let library = ScreenshotLibrary.scan(root)
      return ["build": (library.build as Any?) ?? NSNull(), "locales": library.locales,
              "status": (library.status?.summary as Any?) ?? NSNull(),
              "shots": library.shots.map { shot -> [String: Any] in
                ["scene": shot.name, "locale": shot.locale, "platform": shot.platform.rawValue,
                 "device": (shot.device as Any?) ?? NSNull(), "appearance": shot.appearance.rawValue,
                 "captured": shot.captured.path, "framed": (shot.final?.path as Any?) ?? NSNull(),
                 "width": shot.pixelWidth, "height": shot.pixelHeight,
                 "needsCapture": (shot.state.reason as Any?) ?? NSNull()]
              }]
    case "list_workflows":
      try require(.read, "read workflows")
      return try json(Workflow.load(in: try project(arguments)))
    case "set_workflow":
      let root = try project(arguments)
      // A workflow is commands that run on this Mac, so writing one needs run as well as edit (security audit H6).
      try require(.edit, "change a workflow of \(root.lastPathComponent)")
      try require(.run, "change a workflow of \(root.lastPathComponent), which runs commands")
      var workflow: Workflow = try decode(arguments["workflow"])
      workflow.id = workflow.id.isEmpty ? workflow.name.lowercased().replacingOccurrences(of: " ", with: "-") : workflow.id
      try workflowID(workflow.id)
      if !FileManager.default.fileExists(atPath: Workflow.folder(in: root).path) {
        for other in Workflow.load(in: root) where other.id != workflow.id { try other.save(in: root) }
      }
      try workflow.save(in: root)
      announce(root)
      AgentPermissions.log("Saved the \(workflow.name) workflow of \(root.lastPathComponent)")
      return "Saved .dev/workflows/\(workflow.id).json"
    case "delete_workflow":
      let root = try project(arguments)
      try require(.edit, "delete a workflow of \(root.lastPathComponent)")
      let id = arguments["workflow"] as? String ?? ""
      try workflowID(id)
      guard FileManager.default.fileExists(atPath: Workflow.url(id, in: root).path) else {
        throw ToolError(message: "No workflow \(id).")
      }
      Workflow.delete(id, in: root)
      announce(root)
      AgentPermissions.log("Deleted the \(id) workflow of \(root.lastPathComponent)")
      return "Deleted"
    case "run_workflow":
      let root = try project(arguments)
      let id = arguments["workflow"] as? String ?? ""
      guard let workflow = Workflow.load(in: root).first(where: { $0.id == id }) else {
        throw ToolError(message: "No workflow \(id) in \(root.lastPathComponent).")
      }
      if AgentPermissions.level(.run) == .never { throw ToolError(message: "Starting runs is not allowed for agents (Settings ▸ Agents).") }
      if workflow.steps.contains(where: \.publishes), AgentPermissions.level(.publish) == .never {
        throw ToolError(message: "\(workflow.name) publishes, and publishing is not allowed for agents.")
      }
      let answer = try askApp(["kind": "run", "project": root.path, "workflow": id,
                               "version": arguments["version"] as? String ?? "",
                               "summary": "run \(workflow.name) in \(root.lastPathComponent)"])
      AgentPermissions.log("Asked to run \(workflow.name) in \(root.lastPathComponent): \(answer)")
      return answer
    case "get_store_text":
      try require(.read, "read the store text")
      let texts = StoreTexts(root: try project(arguments))
      let field = try (arguments["field"] as? String).map(storeField)
      let settings = texts.settings()
      let versions = texts.versions()
      let version = arguments["version"] as? String ?? versions.first
      if let version { try StoreTexts.check(version, "version") }
      return [
        "folder": StoreTexts.path, "settings": try json(settings), "versions": versions,
        "version": (version as Any?) ?? NSNull(),
        "privateFiles": texts.privateFileCount(),
        "base": StoreMCP.base(texts, version: version, field: field),
        "fields": StoreMCP.report(texts, version: version, field: field),
      ]
    case "set_store_text":
      let root = try project(arguments)
      try require(.edit, "change the store text of \(root.lastPathComponent)")
      let texts = StoreTexts(root: root)
      let field = try storeField(arguments["field"] as? String ?? "")
      let text: String
      if let value = arguments["value"] as? [String: Any] {
        guard field.isStructured else { throw ToolError(message: "\(field.title) is a text: give text, not value.") }
        text = StoreStructured.serialize(value)
      } else if let given = arguments["text"] as? String {
        text = given
      } else {
        throw ToolError(message: "Give text (value for answers); an empty one removes the file.")
      }
      let address = StoreAddress(
        field: field,
        destination: try (arguments["destination"] as? String).flatMap { $0.isEmpty ? nil : try storeDestination($0) },
        locale: (arguments["locale"] as? String).flatMap { $0.isEmpty || $0 == texts.baseLocale ? nil : $0 },
        version: arguments["version"] as? String)
      if let destination = address.destination, destination.slot(address.field) == nil {
        throw ToolError(message: "\(destination.title) has no \(address.field.title).")
      }
      try texts.write(text, at: address, ready: arguments["ready"] as? Bool)
      if address.locale != nil { try texts.forgetTranslationSource(of: address) }
      announce(root)
      AgentPermissions.log("Changed the \(address.field.title) of \(root.lastPathComponent)")
      let state = texts.entry(address)
      var answer: [String: Any] = [
        "path": StoreTexts.path + (state?.isPrivate == true ? "/private/" : "/") + texts.relativePath(address),
        "private": state?.isPrivate ?? false, "removed": state == nil,
        "limits": StoreMCP.report(texts, version: address.version, field: address.field),
      ]
      if field.isStructured, let state { answer["summary"] = StoreStructured.summary(state.text, field: field) }
      return answer
    case "set_store_settings":
      let root = try project(arguments)
      try require(.edit, "change the store settings of \(root.lastPathComponent)")
      let texts = StoreTexts(root: root)
      var settings = texts.settings()
      if let base = arguments["baseLocale"] as? String { settings.baseLocale = base }
      if let locales = arguments["locales"] as? [String] { settings.locales = locales }
      if let destinations = arguments["destinations"] as? [String] { settings.destinations = try destinations.map(storeDestination) }
      if let bundleID = arguments["bundleID"] as? String { settings.bundleID = bundleID.isEmpty ? nil : bundleID }
      try texts.save(settings)
      announce(root)
      AgentPermissions.log("Changed the store settings of \(root.lastPathComponent)")
      return try json(settings)
    case "draft_store_changelog":
      try require(.read, "read the git log")
      let texts = StoreTexts(root: try project(arguments))
      let draft = blocking { await texts.changelogDraft() }
      let next = blocking { await texts.suggestedVersion() }
      return ["draft": draft, "suggestedVersion": next]
    case "get_runs":
      try require(.read, "read runs")
      let root = try project(arguments)
      return try json(WorkflowHistoryFile.runs(for: root).prefix(10).map { $0 })
    case "get_app_store_status":
      let root = try project(arguments)
      try require(.read, "read \(root.lastPathComponent) in App Store Connect")
      let (api, bundleID, platform) = try appStoreConnect(root, arguments)
      let version = (arguments["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      final class Box: @unchecked Sendable { var value: Result<[String: Any], Error> = .success([:]) }
      let box = Box()
      _ = blocking {
        do { box.value = .success(try await AppStoreStatus.read(api: api, bundleID: bundleID, platform: platform, version: version)) }
        catch { box.value = .failure(error) }
        return ""
      }
      return try box.value.get()
    case "attach_app_store_build":
      let root = try project(arguments)
      let version = arguments["version"] as? String ?? "", build = arguments["build"] as? String ?? ""
      guard !version.isEmpty, !build.isEmpty else { throw ToolError(message: "Give the version and the build number.") }
      try require(.publish, "attach build \(build) to version \(version) of \(root.lastPathComponent) in App Store Connect")
      let (api, bundleID, platform) = try appStoreConnect(root, arguments)
      final class Box: @unchecked Sendable { var value: Result<[String], Error> = .success([]) }
      let box = Box()
      _ = blocking {
        do { box.value = .success(try await AppStoreStatus.attach(api: api, bundleID: bundleID, platform: platform, version: version, build: build)) }
        catch { box.value = .failure(error) }
        return ""
      }
      let lines = try box.value.get()
      AgentPermissions.log("Attached build \(build) to \(version) of \(root.lastPathComponent) in App Store Connect")
      return lines
    case "upload_app_store_screenshots":
      let root = try project(arguments)
      let (api, bundleID, platform) = try appStoreConnect(root, arguments)
      let kinds = try (arguments["devices"] as? [String] ?? []).map { name in
        guard let kind = ScreenshotConfig.Platform(rawValue: name.lowercased()) else {
          throw ToolError(message: "No device kind \"\(name)\": mac, iphone, ipad or duo.")
        }
        return kind
      }
      let files = ScreenshotLibrary.scan(root).uploadFiles(platform: platform, kinds: kinds)
      let count = files.values.map(\.count).reduce(0, +)
      guard count > 0 else {
        throw ToolError(message: "No framed screenshots for \(platform): capture and render_screenshots first.")
      }
      let replace = arguments["replace"] as? Bool ?? true
      try require(.publish, "upload \(count) screenshots of \(root.lastPathComponent) to App Store Connect (\(platform))")
      final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var error: Error?
        func add(_ line: String) { lock.withLock { items.append(line) } }
        var lines: [String] { lock.withLock { items } }
      }
      let box = Box()
      _ = blocking {
        do {
          try await api.uploadScreenshots(
            bundleID: bundleID, platform: platform, files: files, replaceExisting: replace, progress: box.add)
        } catch { box.error = error }
        return ""
      }
      if let error = box.error { throw ToolError(message: (box.lines + [error.localizedDescription]).joined(separator: "\n")) }
      AgentPermissions.log("Uploaded \(count) screenshots of \(root.lastPathComponent) to App Store Connect")
      return box.lines
    case "set_app_store_submission_info":
      let root = try project(arguments)
      let (api, bundleID, platform) = try appStoreConnect(root, arguments)
      let version = (arguments["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      let answers = AppStoreSubmission.Answers(
        thirdPartyContent: arguments["thirdPartyContent"] as? Bool, free: arguments["free"] as? Bool ?? false,
        usesNonExemptEncryption: arguments["usesNonExemptEncryption"] as? Bool)
      try require(.publish, "set the content rights, price and export compliance of \(root.lastPathComponent) in App Store Connect")
      final class Box: @unchecked Sendable { var value: Result<[String], Error> = .success([]) }
      let box = Box()
      _ = blocking {
        do {
          box.value = .success(try await AppStoreSubmission.apply(
            api: api, bundleID: bundleID, platform: platform, version: version, answers: answers))
        } catch { box.value = .failure(error) }
        return ""
      }
      let lines = try box.value.get()
      AgentPermissions.log("Set the submission info of \(root.lastPathComponent) in App Store Connect")
      return lines
    case "publish_store_text":
      let root = try project(arguments)
      let (api, bundleID, platform) = try appStoreConnect(root, arguments)
      let fields = try Set((arguments["fields"] as? [String] ?? []).map(storeField))
      let wanted = (arguments["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      try require(.publish, "publish the store text of \(root.lastPathComponent) to App Store Connect")
      let texts = StoreTexts(root: root)
      let service = AppStoreConnectText(api: api, bundleID: bundleID, platform: platform)
      final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var error: Error?
        func add(_ line: String) { lock.withLock { items.append(line) } }
        var lines: [String] { lock.withLock { items } }
      }
      let box = Box()
      _ = blocking {
        do {
          let live = try await service.fetch(version: wanted)
          let version = wanted ?? live.version
          var plan = texts.publishPlan(destination: .appStore, live: live, version: version)
          if !fields.isEmpty { plan.changes.removeAll { !fields.contains($0.field) } }
          for line in plan.skipped where fields.isEmpty || fields.contains(where: { line.hasPrefix($0.title) }) {
            box.add("Not sent: \(line)")
          }
          for line in plan.overLimit { box.add("Over the limit: \(line)") }
          guard !plan.changes.isEmpty else { box.add("Nothing differs from App Store Connect."); return "" }
          try await service.publish(plan.changes, version: version, progress: box.add)
          try texts.markPublished(plan.changes, destination: .appStore, version: version)
          box.add("Sent: \(plan.changes.map { $0.title + ($0.locale.map { " · \($0)" } ?? "") }.joined(separator: ", "))")
        } catch { box.error = error }
        return ""
      }
      if let error = box.error { throw ToolError(message: (box.lines + [error.localizedDescription]).joined(separator: "\n")) }
      announce(root)
      AgentPermissions.log("Published the store text of \(root.lastPathComponent) to App Store Connect")
      return box.lines
    default:
      throw ToolError(message: "Unknown tool \(name)")
    }
  }

  // MARK: - Helpers

  /// A workflow id is a file name in `.dev/workflows`: no `/` or `..` that would leave it (security audit M17).
  private static func workflowID(_ id: String) throws {
    do { try StoreTexts.check(id, "workflow id") } catch { throw ToolError(message: error.localizedDescription) }
  }

  private static func storeField(_ value: String) throws -> StoreField {
    guard let field = StoreField(rawValue: value) else {
      throw ToolError(message: "No field \"\(value)\". Fields: \(StoreField.allCases.map(\.rawValue).joined(separator: ", ")).")
    }
    return field
  }

  private static func storeDestination(_ value: String) throws -> StoreDestination {
    guard let destination = StoreDestination(rawValue: value) else {
      throw ToolError(message: "No destination \"\(value)\". Destinations: \(StoreDestination.allCases.map(\.rawValue).joined(separator: ", ")).")
    }
    return destination
  }

  /// Waits for async work: requests run one at a time on this server's own queue.
  private static func blocking(_ work: @escaping @Sendable () async -> String) -> String {
    final class Box: @unchecked Sendable { var value = "" }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      box.value = await work()
      done.signal()
    }
    done.wait()
    return box.value
  }

  private static func project(_ arguments: [String: Any]) throws -> URL {
    let value = (arguments["project"] as? String ?? "").trimmingCharacters(in: .whitespaces)
    let known = KnownProjects.read()
    if let entry = known.first(where: { $0.name.caseInsensitiveCompare(value) == .orderedSame || $0.root == value }) {
      return URL(fileURLWithPath: entry.root)
    }
    let expanded = (value as NSString).expandingTildeInPath
    if known.contains(where: { $0.root == expanded }) { return URL(fileURLWithPath: expanded) }
    throw ToolError(message: "No project \"\(value)\" in Dev. Known: \(known.map(\.name).joined(separator: ", ")).")
  }

  /// The App Store Connect key, bundle ID (store.json's) and platform of a project.
  private static func appStoreConnect(_ root: URL, _ arguments: [String: Any]) throws -> (AppStoreConnectAPI, String, String) {
    guard let config = ReleaseConfig.load(from: root) else { throw ToolError(message: "\(root.lastPathComponent) has no release.env.") }
    let api = try AppStoreConnectAPI(config: config)
    guard let bundleID = StoreTexts(root: root).settings().bundleID, !bundleID.isEmpty else {
      throw ToolError(message: "Enter the bundle ID in Store Text's Setup (store.json's bundleID).")
    }
    var platform = (arguments["platform"] as? String ?? "").lowercased()
    if platform.isEmpty { platform = config["APP_STORE_PLATFORM"].isEmpty ? "ios" : config["APP_STORE_PLATFORM"] }
    return (api, bundleID, platform)
  }

  /// Checks the reader's permission; "Ask First" asks the open app.
  private static func require(_ action: AgentPermissions.Action, _ what: String) throws {
    switch AgentPermissions.level(action) {
    case .allow: return
    case .never: throw ToolError(message: "Not allowed: \(what) (Settings ▸ Agents).")
    case .ask:
      let answer = try askApp(["kind": "ask", "summary": what])
      guard answer == "approved" else { throw ToolError(message: "The reader declined: \(what).") }
    }
  }

  /// Posts a request to the app and waits for its answer, opening Dev first
  /// when it is not running.
  private static func askApp(_ request: [String: String]) throws -> String {
    let id = UUID().uuidString
    let semaphore = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var answer: String? }
    let box = Box()
    let observer = Broadcast.observe(AgentChannel.reply) { info in
      guard info["id"] == id else { return }
      box.answer = info["answer"]
      semaphore.signal()
    }
    defer { observer.cancel() }
    var payload = request
    payload["id"] = id
    payload["client"] = AgentPermissions.authorName
    if !DevDesktop.isOwnAppRunning(helperArguments: ["--mcp", "--screenshots"]) {
      DevDesktop.launchOwnApp()
      Thread.sleep(forTimeInterval: 4)
    }
    DispatchQueue.main.async {
      Broadcast.post(AgentChannel.request, payload)
    }
    guard semaphore.wait(timeout: .now() + 300) == .success, let answer = box.answer else {
      throw ToolError(message: "Dev did not answer. Open Dev and try again.")
    }
    if answer.hasPrefix("error:") { throw ToolError(message: String(answer.dropFirst(6))) }
    return answer
  }

  private static func announce(_ root: URL) {
    DispatchQueue.main.async {
      Broadcast.post(AgentChannel.changed, ["project": root.path])
    }
  }

  private static func json<T: Encodable>(_ value: T) throws -> Any {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(value)
    return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
  }

  private static func decode<T: Decodable>(_ value: Any?) throws -> T {
    guard let value, JSONSerialization.isValidJSONObject(value) else { throw ToolError(message: "Expected an object.") }
    let data = try JSONSerialization.data(withJSONObject: value)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    do {
      return try decoder.decode(T.self, from: data)
    } catch {
      throw ToolError(message: "That object does not fit: \(error)")
    }
  }
}

/// The run history file, read by the MCP process.
nonisolated enum WorkflowHistoryFile {
  static var url: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.v57.dev", isDirectory: true)
      .appendingPathComponent("Workflows/history.json")
  }

  static func runs(for root: URL) -> [WorkflowRun] {
    guard let url, let data = try? Data(contentsOf: url),
          let saved = try? JSONDecoder().decode([String: [WorkflowRun]].self, from: data)
    else { return [] }
    return saved[root.path] ?? saved[root.standardizedFileURL.path] ?? []
  }
}
