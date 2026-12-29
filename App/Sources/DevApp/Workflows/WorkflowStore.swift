//
//  WorkflowStore.swift
//  Dev
//

import ComponentKit
import CryptoKit
import DevRunners
import Foundation
import GitHubKit
import Observation
import PlatformBroadcast
import VaultKit

/// Every project's workflows, their run history, the run in flight and the
/// triggers that start runs on their own. Owned once by ContentView.
///
/// A run executes its steps in order; a step marked `parallel` runs together
/// with the one before it (Test on this Mac and on two VMs at once). release.sh
/// steps run through the bundled script, a Windows or Linux one with the VM as
/// its `--host` (release.sh copies the sources there and brings the packages
/// back); commands run in a login shell in the project folder, and VM commands
/// through `VMRunner.process`, which copies the project into the VM first. Every
/// release.sh step of a run writes to the run's own folder, and the files they
/// report are the run's artifacts, kept in the history until deleted. Steps that
/// publish (notarize, GitHub, App Store Connect, the stores) ask before they
/// start unless the reader started the run and confirmed it up front.
@Observable
final class WorkflowStore {
  /// The workflows read from each project's `.dev/workflows`.
  private(set) var workflows: [URL: [Workflow]] = [:]
  /// Each project's finished runs, newest first, and the one in flight.
  private(set) var history: [URL: [WorkflowRun]] = [:]
  /// The run in flight per project (at most one).
  private(set) var active: [URL: WorkflowRun] = [:]
  /// The full log of each step of the runs this session made: run id → step id → lines.
  private(set) var logs: [UUID: [String: [String]]] = [:]
  /// The publishing steps waiting for the reader's go-ahead, the longest waiting first: one per run at most, and runs of
  /// several projects can wait together.
  private(set) var confirmations: [Confirmation] = []
  /// Why the last start was refused, shown once.
  var notice: String?
  /// How far each run's result archive has come while Export makes it: run id → progress.
  private(set) var exportProgress: [UUID: ExportProgress] = [:]

  struct ExportProgress: Equatable {
    var done: Int
    var total: Int
    /// The file being added.
    var file: String
  }

  struct Confirmation: Identifiable {
    let id = UUID()
    let root: URL
    let workflowName: String
    let steps: [String]
    let startedBy: String
    fileprivate let answer: (Bool) -> Void
  }

  /// The VMs a step can run on; set by ContentView.
  @ObservationIgnored weak var vms: VMStore?
  @ObservationIgnored private var tasks: [URL: Task<Void, Never>] = [:]
  @ObservationIgnored private var processes: [URL: [LineProcess]] = [:]
  @ObservationIgnored private var triggerTimer: Timer?
  /// The project folders the triggers watch; set from the sidebar's projects. Their workflow files load at once, so the
  /// sidebar's Approvals counts the ones waiting before any tab opened (a project without files would only show the
  /// defaults, which wait for nothing: those load when its tab asks).
  @ObservationIgnored var watchedRoots: [URL] = [] {
    didSet { reloadWorkflowFiles(onlyNew: true) }
  }

  /// Reads the workflow files of the watched projects that have `.dev/workflows` (all of them, or only those not read
  /// yet): files changed in git or by an agent show up in the sidebar's Approvals.
  func reloadWorkflowFiles(onlyNew: Bool = false) {
    for root in watchedRoots where !onlyNew || workflows[root] == nil {
      var isFolder: ObjCBool = false
      if FileManager.default.fileExists(atPath: Workflow.folder(in: root).path, isDirectory: &isFolder), isFolder.boolValue {
        workflows[root] = Workflow.load(in: root)
      }
    }
  }
  /// The window's vault; set by ContentView.
  @ObservationIgnored var vault: Vault?
  /// The account each run in flight releases with (`VaultProjects.account(of:)`), by project folder.
  @ObservationIgnored private var accounts: [URL: String] = [:]

  init() {
    loadHistory()
    // Hub runners connect only once the reader turned them on (Settings ▸ Runners)
    Runners.apply()
    #if DEBUG
      Task { await listenForDebugCommands() }
    #endif
    triggerTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkTriggers() }
    }
  }

  // MARK: - Workflows

  func workflows(for root: URL) -> [Workflow] {
    if let known = workflows[root] { return known }
    let loaded = Workflow.load(in: root)
    workflows[root] = loaded
    return loaded
  }

  func reload(_ root: URL) {
    workflows[root] = Workflow.load(in: root)
  }

  // MARK: - Approvals

  /// Bumped when an approval changes, so the tab redraws.
  private(set) var approvalChanges = 0

  /// Whether a trigger or an agent may start this workflow as its file is now (`WorkflowApprovals`).
  func isApproved(_ workflow: Workflow, in root: URL) -> Bool {
    _ = approvalChanges
    return WorkflowApprovals.isApproved(workflow, in: root)
  }

  /// The workflows with a trigger that wait for the reader's approval (new, or changed since it was approved) in the
  /// sidebar's projects, by project folder and name: their triggers start nothing until then. Only files on disk: a
  /// project without `.dev/workflows` shows Dev's defaults, which nobody wrote yet.
  var unapproved: [UnapprovedWorkflow] {
    _ = approvalChanges
    return Self.unapproved(in: workflows, roots: watchedRoots)
  }

  static func unapproved(in workflows: [URL: [Workflow]], roots: [URL]) -> [UnapprovedWorkflow] {
    let roots = Set(roots.map(\.standardizedFileURL.path))
    return workflows
      .filter { roots.contains($0.key.standardizedFileURL.path) }
      .sorted { $0.key.lastPathComponent.localizedStandardCompare($1.key.lastPathComponent) == .orderedAscending }
      .flatMap { root, workflows in
        workflows.filter {
          $0.trigger.isSet && !WorkflowApprovals.isApproved($0, in: root)
            && FileManager.default.fileExists(atPath: Workflow.url($0.id, in: root).path)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        .map { UnapprovedWorkflow(root: root, workflow: $0) }
      }
  }

  /// A workflow file waiting for approval, named by its project and id: projects share ids (`release`,
  /// `pull-request`), so the id alone would show one project's row for all of them.
  struct UnapprovedWorkflow: Identifiable {
    let root: URL
    let workflow: Workflow
    var id: String { root.standardizedFileURL.path + "#" + workflow.id }
  }

  /// The reader approved the workflow's steps as shown: its triggers start runs, and agents may ask to run it.
  func approve(_ workflow: Workflow, in root: URL) {
    WorkflowApprovals.approve(workflow, in: root)
    approvalChanges += 1
  }

  /// Writes a workflow (and, the first time, the defaults beside it, so the
  /// folder always holds every workflow the tab shows). A workflow the reader
  /// edits in the app is approved as saved.
  func save(_ workflow: Workflow, in root: URL) throws {
    var all = workflows(for: root)
    let onDisk = FileManager.default.fileExists(atPath: Workflow.folder(in: root).path)
    if let index = all.firstIndex(where: { $0.id == workflow.id }) {
      all[index] = workflow
    } else {
      all.append(workflow)
    }
    if !onDisk {
      for other in all where other.id != workflow.id { try other.save(in: root) }
    }
    try workflow.save(in: root)
    approve(workflow, in: root)
    workflows[root] = all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func delete(_ id: String, in root: URL) {
    Workflow.delete(id, in: root)
    WorkflowApprovals.forget(id, in: root)
    approvalChanges += 1
    workflows[root]?.removeAll { $0.id == id }
  }

  // MARK: - Runs

  func runs(for root: URL) -> [WorkflowRun] {
    (active[root].map { [$0] } ?? []) + (history[root] ?? [])
  }

  func isRunning(_ root: URL) -> Bool { active[root] != nil }

  /// The last finished run of a workflow, for the Overview.
  func lastRun(of workflowID: String, in root: URL) -> WorkflowRun? {
    runs(for: root).first { $0.workflowID == workflowID }
  }

  /// Starts a run. `confirmedPublishing` is true when the reader already agreed
  /// to the publishing steps (the Run button asks before calling this).
  func start(
    _ workflow: Workflow, in root: URL, version: String? = nil, startedBy: String = String(localized: "you"),
    confirmedPublishing: Bool = false
  ) {
    guard active[root] == nil else {
      notice = String(localized: "\(root.lastPathComponent) already has a run in flight.")
      return
    }
    var run = WorkflowRun(workflowID: workflow.id, workflowName: workflow.name, startedBy: startedBy)
    run.version = version?.trimmingCharacters(in: .whitespaces).nilIfEmpty
    run.steps = workflow.steps.map { step in
      var stepRun = WorkflowRun.StepRun(id: step.id, name: step.name, runner: step.runnerTitle)
      if step.hubRequirement != nil {
        let count = step.jobCount
        stepRun.jobs = (1...count).map { shard in
          .init(id: Self.jobLogID(step.id, shard), title: count > 1 ? String(localized: "Shard \(shard) of \(count)") : step.name)
        }
      }
      return stepRun
    }
    active[root] = run
    logs[run.id] = [:]
    // Taken at the start, so switching the window's account doesn't change a run in flight.
    accounts[root] = VaultProjects.of(vault ?? .shared).account(of: root)
    tasks[root] = Task { [weak self] in
      await self?.execute(workflow, runID: run.id, root: root, confirmedPublishing: confirmedPublishing)
    }
  }

  func cancel(_ root: URL) {
    processes[root]?.forEach { $0.terminate() }
    tasks[root]?.cancel()
  }

  private func execute(_ workflow: Workflow, runID: UUID, root: URL, confirmedPublishing: Bool) async {
    let count = await LineProcess.run("/usr/bin/git", ["rev-list", "--count", "HEAD"], directory: root)
    let commit = await LineProcess.run("/usr/bin/git", ["rev-parse", "--short", "HEAD"], directory: root)
    update(root) {
      $0.buildNumber = Int(count.output.trimmingCharacters(in: .whitespacesAndNewlines))
      $0.commit = commit.status == 0 ? commit.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
      $0.output = Self.outputFolder(for: $0, in: root).path
    }

    // Stages: a step marked parallel joins the stage before it.
    var stages: [[Workflow.Step]] = []
    for step in workflow.steps {
      if step.parallel, !stages.isEmpty { stages[stages.count - 1].append(step) } else { stages.append([step]) }
    }

    for step in workflow.steps {
      if let vm = step.vmName { RunMachines.shared.users[vm, default: []].insert(runID) }
    }

    var failed = false
    for (index, stage) in stages.enumerated() {
      defer {
        // A VM no later stage uses shuts down before the next stage starts (one VM at a time: Windows is off before
        // Ubuntu boots).
        let later = Set(stages[(index + 1)...].joined().compactMap(\.vmName))
        for vm in Set(stage.compactMap(\.vmName)).subtracting(later) {
          await RunMachines.shared.release(vm, from: runID, store: vms)
        }
      }
      if Task.isCancelled { break }
      if failed && !workflow.continueOnFailure {
        for step in stage { setStep(root, step.id) { $0.state = .skipped; $0.note = String(localized: "an earlier step failed") } }
        continue
      }
      let publishing = stage.filter(\.publishes)
      if !publishing.isEmpty, !confirmedPublishing {
        let ok = await ask(root: root, workflow: workflow.name, steps: publishing.map(\.name))
        if !ok {
          for step in stage { setStep(root, step.id) { $0.state = .skipped; $0.note = String(localized: "not confirmed") } }
          failed = true
          continue
        }
      }
      let results = await withTaskGroup(of: Bool.self) { group in
        for step in stage {
          group.addTask { @MainActor [weak self] in
            await self?.run(step, workflowID: workflow.id, runID: runID, root: root) ?? false
          }
        }
        var all: [Bool] = []
        for await result in group { all.append(result) }
        return all
      }
      if results.contains(false) { failed = true }
    }

    let cancelled = Task.isCancelled
    update(root) { run in
      for index in run.steps.indices where run.steps[index].state == .waiting || run.steps[index].state == .running {
        run.steps[index].state = cancelled ? .skipped : run.steps[index].state
        if cancelled { run.steps[index].note = String(localized: "cancelled") }
      }
      // A Hub step's jobs that never ran end with it
      for index in run.steps.indices {
        for job in (run.steps[index].jobs ?? []).indices where [.waiting, .running].contains(run.steps[index].jobs![job].state) {
          run.steps[index].jobs![job].state = .skipped
        }
      }
      run.finishedAt = Date()
      run.state = cancelled ? .cancelled : (failed ? .failed : .passed)
      if !cancelled { KitSound.play(failed ? .failure : .success) }
    }
    if let finished = active[root] {
      history[root, default: []].insert(finished, at: 0)
      trimHistory(root)
    }
    active[root] = nil
    tasks[root] = nil
    processes[root] = nil
    accounts[root] = nil
    saveHistory()
    // The VMs of stages a cancel never reached.
    for (vm, users) in RunMachines.shared.users where users.contains(runID) {
      await RunMachines.shared.release(vm, from: runID, store: vms)
    }
  }

  /// Runs one step and answers whether it passed.
  private func run(_ step: Workflow.Step, workflowID: String, runID: UUID, root: URL) async -> Bool {
    setStep(root, step.id) { $0.state = .running; $0.startedAt = Date() }
    let version = active[root]?.version
    var passed: Bool
    switch step.kind {
    case .release:
      passed = await runRelease(step, step.releaseStep ?? "", runID: runID, root: root, version: version)
    case .screenshots:
      passed = await runRelease(step, "screenshots", runID: runID, root: root, version: version)
      if passed {
        append(runID, step.id, root, "Framing with .dev/screenshots.json")
        let report = await ScreenshotProcessor.processLatest(in: root)
        for line in report.lines { append(runID, step.id, root, line) }
        passed = report.succeeded
      }
    case .command:
      if step.hubRequirement != nil {
        passed = await runOnHub(step, workflowID: workflowID, runID: runID, root: root)
      } else if let vmName = step.vmName {
        passed = await runOnVM(step, vmName: vmName, runID: runID, root: root)
      } else if step.sshHost != nil {
        setStep(root, step.id) { $0.note = String(localized: "An SSH build machine runs release steps only") }
        passed = false
      } else {
        let process = LineProcess("/bin/bash", ["-lc", step.command ?? ""], directory: root)
        let requested = PublishRequest()
        passed = await stream(process, stepID: step.id, runID: runID, root: root) { line in
          if let file = GitHubReleaseRequest.file(fromMarker: line) { requested.file = file }
        } == 0
        if passed, let file = requested.file {
          passed = await publishRelease(file, step: step, runID: runID, root: root)
        }
      }
    }
    setStep(root, step.id) {
      $0.finishedAt = Date()
      if $0.state == .running { $0.state = passed ? .passed : .failed }
    }
    return passed
  }

  private func runRelease(_ step: Workflow.Step, _ name: String, runID: UUID, root: URL, version: String?) async -> Bool {
    let stepID = step.id
    guard let script = ReleaseRunner.scriptURL else {
      setStep(root, stepID) { $0.note = String(localized: "release.sh is missing from the app") }
      return false
    }
    var arguments = [script.path, "--project", root.path]
    if let output = active[root]?.output { arguments += ["--output", output] }
    if let platform = step.platform { arguments += ["--platform", platform] }
    // Windows and Linux build on their VM: release.sh copies the sources there and brings the packages back.
    if let vmName = step.vmName {
      guard let target = await vmTarget(vmName, stepID: stepID, runID: runID, root: root) else { return false }
      arguments += ["--host", target.target]
    } else if let host = step.sshHost {
      // Another build machine over SSH (not a UTM machine): release.sh takes user@address:port as it is.
      arguments += ["--host", host]
    }
    if let version { arguments += ["--version", version] }
    // The run's build number and commit, not the branch's as it is now: every step of the run agrees.
    if let run = active[root] {
      if let build = run.buildNumber { arguments += ["--build", String(build)] }
      if let commit = run.commit { arguments += ["--commit", commit] }
    }
    arguments.append(name)
    // No token: the GitHub step only says what to publish, and Dev publishes it below with the project account's
    // sign-in.
    let process = LineProcess("/bin/bash", arguments, directory: root, environment: ReleaseRunner.environment(for: root))
    let requested = PublishRequest()
    let status = await stream(process, stepID: stepID, runID: runID, root: root) { [weak self] line in
      // release.sh's markers: a skipped step passes, a failed one says why, an artifact joins the run, a publish
      // request is kept for afterwards.
      guard line.hasPrefix("::") else { return }
      if let file = GitHubReleaseRequest.file(fromMarker: line) {
        requested.file = file
        return
      }
      if let file = AppStoreUploadRequest.file(fromMarker: line) {
        requested.appStore = file
        return
      }
      if let artifact = WorkflowRun.Artifact(marker: line, stepID: stepID) {
        self?.update(root) { run in
          var files = run.files.filter { $0.path != artifact.path }
          files.append(artifact)
          run.artifacts = files
        }
        return
      }
      let parts = line.dropFirst(2).split(separator: " ", maxSplits: 2).map(String.init)
      // The version release.sh read off the project: Export's result archive is named with it without asking
      // xcodebuild again.
      if parts.first == "finished", parts.count > 1 {
        self?.update(root) { if $0.version == nil { $0.version = parts[1] } }
      } else if parts.first == "skip" {
        self?.setStep(root, stepID) { $0.state = .skipped; $0.note = parts.count > 2 ? parts[2] : nil }
      } else if parts.first == "fail" {
        self?.setStep(root, stepID) { $0.note = parts.count > 2 ? parts[2] : nil }
      }
    }
    await measureArtifacts(of: stepID, in: root)
    guard status == 0 else { return false }
    if let file = requested.file { return await publishRelease(file, step: step, runID: runID, root: root) }
    if let file = requested.appStore { return await attachAppStoreBuild(file, stepID: stepID, runID: runID, root: root) }
    return true
  }

  /// The `::publish github <file>` and `::publish appstore <file>` a step's script printed.
  private final class PublishRequest: @unchecked Sendable {
    var file: URL?
    var appStore: URL?
  }

  /// Waits for App Store Connect to process the build the appstore step uploaded and attaches it to its version, with
  /// the App Store Connect key (in-process; the script only names the build). The step was confirmed with the run.
  private func attachAppStoreBuild(_ file: URL, stepID: String, runID: UUID, root: URL) async -> Bool {
    let log: @Sendable (String) -> Void = { [weak self] line in
      Task { @MainActor in self?.append(runID, stepID, root, line) }
    }
    do {
      let request = try AppStoreUploadRequest.load(file)
      guard let config = ReleaseConfig.load(from: root) else { throw AppStoreConnectAPI.Failure(message: "No release.env.") }
      let api = try AppStoreConnectAPI(config: config)
      try await AppStoreBuildPublisher.attach(request, api: api, log: log)
      return true
    } catch {
      append(runID, stepID, root, error.localizedDescription)
      setStep(root, stepID) { $0.note = error.localizedDescription }
      return false
    }
  }

  /// Publishes the GitHub release a step's script asked for, in-process with the project account's sign-in
  /// (GitHubKit), signing its Windows and Linux files with the release key: the token and the key never reach the
  /// script, its environment or the log (security audit H1, M4). Only to the project's own repository (release.env's
  /// GITHUB_REPO or the origin remote) and only files of the project or the run. A release step was confirmed with
  /// the run (it publishes); a command step asks now, naming the release.
  private func publishRelease(_ file: URL, step: Workflow.Step, runID: UUID, root: URL) async -> Bool {
    let stepID = step.id
    let log: @Sendable (String) -> Void = { [weak self] line in
      Task { @MainActor in self?.append(runID, stepID, root, line) }
    }
    do {
      var folders = [root]
      if let output = active[root]?.output { folders.append(URL(fileURLWithPath: output)) }
      let request = try GitHubReleaseRequest.load(file)
        .validated(allowedRepositories: await Self.repositories(of: root), folders: folders)
      if step.kind != .release {
        let workflow = active[root]?.workflowName ?? step.name
        guard await ask(root: root, workflow: workflow, steps: ["Publish \(request.summary)"]) else {
          append(runID, stepID, root, "not published: not confirmed")
          setStep(root, stepID) { $0.note = String(localized: "not confirmed") }
          return false
        }
      }
      let account = accounts[root] ?? VaultAccount.personal.id
      guard let token = (try? KeychainTokenStore.forAccount(account).load())?.token else {
        append(runID, stepID, root, "not published: this account has no GitHub sign-in (sign in with the Git app; Dev shares it through the vault)")
        setStep(root, stepID) { $0.note = String(localized: "no GitHub sign-in") }
        return false
      }
      append(runID, stepID, root, "publishing \(request.summary)")
      _ = try await GitHubReleasePublisher.publish(
        request, api: GitHubAPI(token: token), signingKey: { try ReleaseSigningKey.load() }, log: log)
      return true
    } catch {
      append(runID, stepID, root, "not published: \(error.localizedDescription)")
      setStep(root, stepID) { $0.note = String(localized: "not published") }
      return false
    }
  }

  /// The repositories a project's run may publish to: its release.env's GITHUB_REPO and its origin remote.
  static func repositories(of root: URL) async -> Set<String> {
    var repositories = Set<String>()
    if let repository = ReleaseConfig.load(from: root)?["GITHUB_REPO"], !repository.isEmpty {
      repositories.insert(repository)
    }
    let remote = await LineProcess.run("/usr/bin/git", ["remote", "get-url", "origin"], directory: root)
    let origin = ReleaseConfig.githubRepo(from: remote.output)
    if !origin.isEmpty { repositories.insert(origin) }
    return repositories
  }

  /// The sizes of a step's files, read off the main thread once it has finished.
  private func measureArtifacts(of stepID: String, in root: URL) async {
    let files = active[root]?.files.filter { $0.stepID == stepID } ?? []
    guard !files.isEmpty else { return }
    let sizes = await Task.detached(priority: .utility) {
      Dictionary(files.map { ($0.path, WorkflowRun.Artifact.size(of: $0.url)) }, uniquingKeysWith: { a, _ in a })
    }.value
    update(root) { run in
      run.artifacts = run.files.map { file in
        var file = file
        if let size = sizes[file.path] { file.size = size }
        return file
      }
    }
  }

  #if DEBUG
    /// The store that answers debug commands.
    private static weak var debugAnswerer: WorkflowStore?

    /// Debug builds take commands without a click: post the distributed notification `dev.v57.dev.workflows` with
    /// `run <workflow id> <project folder>`, `cancel <project folder>`, or `dump <project folder>` (the run in flight
    /// or the last one, with each step's jobs, runners and log tails, to /tmp/dev-workflows.txt). One window's store
    /// answers, as with agent requests: every window's store started its own run.
    private func listenForDebugCommands() async {
      for await note in Broadcast.messages(named: "dev.v57.dev.workflows") {
        if Self.debugAnswerer == nil { Self.debugAnswerer = self }
        guard Self.debugAnswerer === self, let command = note[Broadcast.objectKey] else { continue }
        let parts = command.split(separator: " ", maxSplits: 2).map(String.init)
        switch parts.first {
        case "run" where parts.count == 3:
          let root = URL(fileURLWithPath: parts[2])
          reload(root)
          if let workflow = workflows(for: root).first(where: { $0.id == parts[1] }) {
            start(workflow, in: root, startedBy: "debug command")
          } else {
            notice = "No workflow \(parts[1]) in \(root.path)"
          }
        case "cancel" where parts.count == 2: cancel(URL(fileURLWithPath: parts[1]))
        case "dump" where parts.count == 2:
          let root = URL(fileURLWithPath: parts[1])
          var lines = ["hub: \(Runners.shared.status) runners: " + Runners.shared.runners.map {
            "\($0.name)[\($0.info?.kind ?? "?") trusted=\($0.trusted) job=\($0.info?.job?.id ?? "-")]"
          }.joined(separator: " ")]
          if let run = active[root] ?? runs(for: root).first {
            lines.append("run \(run.workflowName) \(run.state.rawValue) commit \(run.commit ?? "-")")
            for step in run.steps {
              lines.append("  step \(step.id) \(step.state.rawValue) \(step.note ?? "")")
              for job in step.jobs ?? [] {
                let tail = (logs[run.id]?[job.id] ?? []).suffix(3).joined(separator: " | ")
                lines.append("    job \(job.title) \(job.state.rawValue) on \(job.runner ?? "-") \(job.note ?? "") :: \(tail)")
              }
            }
          }
          try? lines.joined(separator: "\n").write(toFile: "/tmp/dev-workflows.txt", atomically: true, encoding: .utf8)
        default: break
        }
      }
    }
  #endif

  // MARK: - Hub runners

  /// The log key of a Hub step's job: `<step>#<shard from 1>`.
  static func jobLogID(_ stepID: String, _ shard: Int) -> String { "\(stepID)#\(shard)" }

  /// Runs a command step on the Hub's runners: one job per shard at the pushed HEAD, each sent to a runner that has
  /// what the step needs (`Runners.shared`, RunnerPlan), with its own live log. Runners fetch the commit from the
  /// project's `origin` and read the command from the workflow file committed there.
  private func runOnHub(_ step: Workflow.Step, workflowID: String, runID: UUID, root: URL) async -> Bool {
    guard let requirement = step.hubRequirement else { return false }
    func fail(_ note: String) -> Bool {
      setStep(root, step.id) { stepRun in
        stepRun.note = note
        for index in (stepRun.jobs ?? []).indices { stepRun.jobs?[index].state = .skipped }
      }
      append(runID, step.id, root, note)
      return false
    }
    guard Runners.shared.status != .off else {
      return fail(String(localized: "Hub runners are off: turn them on in Settings ▸ Runners"))
    }
    let remote = await LineProcess.run("/usr/bin/git", ["remote", "get-url", "origin"], directory: root)
    let head = await LineProcess.run("/usr/bin/git", ["rev-parse", "HEAD"], directory: root)
    let repo = remote.output.trimmingCharacters(in: .whitespacesAndNewlines)
    let commit = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard remote.status == 0, !repo.isEmpty else {
      return fail(String(localized: "No origin remote: runners fetch the commit from the project's origin"))
    }
    guard head.status == 0, commit.count == 40 else { return fail(String(localized: "No commit to run")) }
    let pushed = await LineProcess.run("/usr/bin/git", ["branch", "-r", "--contains", commit], directory: root)
    guard pushed.status == 0, !pushed.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return fail(String(localized: "HEAD (\(commit.prefix(7))) isn't pushed: runners fetch it from \(repo)"))
    }
    let file = ".dev/workflows/\(workflowID).json"
    let changed = await LineProcess.run("/usr/bin/git", ["status", "--porcelain", "--", file], directory: root)
    if !changed.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      append(runID, step.id, root, "\(file) has changes that aren't committed: runners run the step as committed")
    }

    let run = runID.uuidString.prefix(8).lowercased()
    let jobs = RunnerPlan.jobs(
      run: String(run), workflow: workflowID, step: step.id, shards: step.shards, repo: repo, commit: commit)
    let results = await withTaskGroup(of: Bool.self) { group in
      for (index, job) in jobs.enumerated() {
        group.addTask { @MainActor [weak self] in
          await self?.runJob(job, shard: index + 1, step: step.id, requirement: requirement, runID: runID, root: root) ?? false
        }
      }
      var all: [Bool] = []
      for await result in group { all.append(result) }
      return all
    }
    let failures = (active[root]?.steps.first { $0.id == step.id }?.jobs ?? []).filter { $0.state == .failed }
    if let first = failures.first {
      setStep(root, step.id) { $0.note = jobs.count > 1 ? "\(first.title): \(first.note ?? "failed")" : first.note }
    }
    return !results.isEmpty && !results.contains(false)
  }

  private func runJob(
    _ job: RunnerJob, shard: Int, step stepID: String, requirement: RunnerRequirement, runID: UUID, root: URL
  ) async -> Bool {
    let logID = Self.jobLogID(stepID, shard)
    setJob(root, stepID, logID) { $0.state = .running; $0.startedAt = Date() }
    let result = await Runners.shared.run(job, requirement: requirement) { [weak self] event in
      guard let self else { return }
      switch event {
      case .assigned(let runner):
        setJob(root, stepID, logID) { $0.runner = runner; $0.note = nil }
        append(runID, stepID, root, "Runner: \(runner)", log: logID)
      case .line(let line):
        append(runID, stepID, root, line, log: logID)
      case .waiting(let why):
        setJob(root, stepID, logID) { $0.note = why }
        append(runID, stepID, root, why, log: logID)
      }
    }
    if let reason = result.reason, result.state != "passed" { append(runID, stepID, root, reason, log: logID) }
    setJob(root, stepID, logID) { job in
      job.finishedAt = Date()
      job.state = result.passed ? .passed : (result.state == "cancelled" ? .skipped : .failed)
      if job.runner == nil, let runner = result.runner { job.runner = runner }
      job.note = result.passed ? nil : (result.reason ?? result.exitCode.map { String(localized: "exit \($0)") })
    }
    return result.passed
  }

  private func setJob(_ root: URL, _ stepID: String, _ logID: String, _ change: (inout WorkflowRun.StepRun.Job) -> Void) {
    setStep(root, stepID) { step in
      guard let index = step.jobs?.firstIndex(where: { $0.id == logID }) else { return }
      change(&step.jobs![index])
    }
  }

  private func runOnVM(_ step: Workflow.Step, vmName: String, runID: UUID, root: URL) async -> Bool {
    guard let target = await vmTarget(vmName, stepID: step.id, runID: runID, root: root) else { return false }
    let process = VMRunner.process(
      project: root, on: target.target, system: target.system,
      command: step.command ?? VMRunner.defaultCommand(for: root, system: target.system))
    return await stream(process, stepID: step.id, runID: runID, root: root) == 0
  }

  /// Where a step reaches a UTM machine over SSH (`user@address`) and its system, starting it first when it is
  /// off; nil, with the step's note saying why, when it can't be reached.
  private func vmTarget(
    _ vmName: String, stepID: String, runID: UUID, root: URL
  ) async -> (target: String, system: VirtualMachine.System)? {
    guard let store = vms else { return nil }
    // UTM's state now, not the list's: a machine stopped outside Dev (by hand, a script, the Mac's sleep) still showed
    // as started, so the step waited for an SSH that never came instead of starting it (2026-11-25).
    await store.refresh()
    guard let vm = store.machines.first(where: { $0.name == vmName }) else {
      setStep(root, stepID) { $0.note = String(localized: "no UTM machine named \(vmName)") }
      return nil
    }
    if let stopping = RunMachines.shared.stopping[vm.id] {
      append(runID, stepID, root, "Waiting for \(vm.name) to shut down…")
      await stopping.value
      await store.refresh()
    }
    if store.machines.first(where: { $0.id == vm.id })?.status.isRunning != true {
      append(runID, stepID, root, "Starting \(vm.name)…")
      RunMachines.shared.started[vm.name] = vm
      await store.start(vm)
    }
    // Until SSH answers, not just until there's an address: a machine that just started has none of its own yet, and
    // the one known from before (its `.local` name, last boot's lease) failed the step at once.
    var address: String?
    for _ in 0..<60 {
      if let found = await store.address(of: vm) {
        if await VMStore.answersSSH(found) { address = found; break }
        store.forgetAddress(of: vm)
      }
      try? await Task.sleep(for: .seconds(4))
      if Task.isCancelled { return nil }
    }
    guard let address else {
      setStep(root, stepID) { $0.note = String(localized: "\(vm.name) didn't answer over SSH") }
      return nil
    }
    let settings = VMSettings.load(vm.id)
    let user = settings.user.isEmpty ? VMStore.sshUser(for: vm) : settings.user
    return ("\(user)@\(address)", settings.system ?? vm.guessedSystem)
  }

  /// Streams a process into the step's log; answers its exit code.
  private func stream(
    _ process: LineProcess, stepID: String, runID: UUID, root: URL, onLine: ((String) -> Void)? = nil
  ) async -> Int32 {
    processes[root, default: []].append(process)
    do {
      for try await line in process.lines() {
        append(runID, stepID, root, line)
        onLine?(line)
      }
    } catch {
      append(runID, stepID, root, "could not start: \(error.localizedDescription)")
      return -1
    }
    return process.status ?? -1
  }

  /// Adds a line to a step's log, or to one of its jobs' logs (`log`, a Hub step's `<step>#<shard>`).
  private func append(_ runID: UUID, _ stepID: String, _ root: URL, _ line: String, log: String? = nil) {
    let key = log ?? stepID
    logs[runID, default: [:]][key, default: []].append(line)
    if logs[runID]![key]!.count > 20_000 { logs[runID]![key]!.removeFirst(5_000) }
    setStep(root, stepID) { step in
      step.logTail.append(line)
      if step.logTail.count > 12 { step.logTail.removeFirst(step.logTail.count - 12) }
    }
  }

  private func update(_ root: URL, _ change: (inout WorkflowRun) -> Void) {
    guard var run = active[root] else { return }
    change(&run)
    active[root] = run
  }

  private func setStep(_ root: URL, _ stepID: String, _ change: (inout WorkflowRun.StepRun) -> Void) {
    update(root) { run in
      guard let index = run.steps.firstIndex(where: { $0.id == stepID }) else { return }
      change(&run.steps[index])
    }
  }

  // MARK: - Confirmation

  func ask(root: URL, workflow: String, steps: [String]) async -> Bool {
    let startedBy = active[root]?.startedBy ?? String(localized: "you")
    return await withCheckedContinuation { continuation in
      confirmations.append(Confirmation(root: root, workflowName: workflow, steps: steps, startedBy: startedBy) {
        continuation.resume(returning: $0)
      })
    }
  }

  /// What the project's run waits for, if anything.
  func confirmation(for root: URL) -> Confirmation? { confirmations.first { $0.root == root } }

  /// The reader's answer. A second one for the same step (its dialog closing, say) does nothing.
  func answer(_ confirmation: Confirmation, _ ok: Bool) {
    guard let index = confirmations.firstIndex(where: { $0.id == confirmation.id }) else { return }
    confirmations.remove(at: index).answer(ok)
  }

  // MARK: - Triggers

  /// Starts the runs whose trigger fired: a new commit on the watched branch, a
  /// new tag that matches, or the daily time passing. Only workflows the reader
  /// approved, unchanged since, start on their own (security audit H6): a new or
  /// changed file, from git or an agent, waits in the Workflows tab.
  func checkTriggers() {
    guard !LaunchOptions.isScreenshotMode else { return }
    for root in watchedRoots where active[root] == nil {
      reload(root)
      for workflow in Self.triggerable(workflows(for: root), in: root) {
        Task { [weak self] in
          guard let self, let reason = await self.firedTrigger(workflow, in: root) else { return }
          guard self.active[root] == nil else { return }
          self.start(workflow, in: root, startedBy: reason)
        }
      }
    }
  }

  /// The workflows whose triggers are checked: those with a trigger that the reader approved as they are now.
  static func triggerable(_ workflows: [Workflow], in root: URL) -> [Workflow] {
    workflows.filter { $0.trigger.isSet && WorkflowApprovals.isApproved($0, in: root) }
  }

  private func firedTrigger(_ workflow: Workflow, in root: URL) async -> String? {
    let defaults = UserDefaults.standard
    let key = "workflow.trigger.\(Self.hash(root)).\(workflow.id)"
    if let branch = workflow.trigger.branch, !branch.isEmpty {
      let head = await LineProcess.run("/usr/bin/git", ["rev-parse", branch], directory: root)
      let sha = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
      if head.status == 0, !sha.isEmpty {
        let seen = defaults.string(forKey: key + ".branch")
        defaults.set(sha, forKey: key + ".branch")
        if let seen, seen != sha { return String(localized: "commit on \(branch)") }
      }
    }
    if let pattern = workflow.trigger.tag, !pattern.isEmpty {
      let tags = await LineProcess.run("/usr/bin/git", ["tag", "--list", pattern, "--sort=-creatordate"], directory: root)
      let newest = tags.output.split(separator: "\n").first.map(String.init) ?? ""
      if tags.status == 0, !newest.isEmpty {
        let seen = defaults.string(forKey: key + ".tag")
        defaults.set(newest, forKey: key + ".tag")
        if let seen, seen != newest { return String(localized: "tag \(newest)") }
      }
    }
    if let daily = workflow.trigger.daily, let time = Self.time(daily) {
      let calendar = Calendar.current
      let now = Date()
      guard let due = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: now),
            now >= due else { return nil }
      let last = defaults.object(forKey: key + ".daily") as? Date ?? .distantPast
      if last < due {
        defaults.set(now, forKey: key + ".daily")
        return String(localized: "schedule")
      }
    }
    return nil
  }

  private static func time(_ text: String) -> (hour: Int, minute: Int)? {
    let parts = text.split(separator: ":").compactMap { Int($0) }
    guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
    return (parts[0], parts[1])
  }

  // MARK: - Release history

  /// A run's own folder for release.sh's `--output`: `build/release/runs/<date>-<build>` in the project.
  static func outputFolder(for run: WorkflowRun, in root: URL) -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    let name = formatter.string(from: run.startedAt) + (run.buildNumber.map { "-\($0)" } ?? "")
    return root.appendingPathComponent("build/release/runs/\(name)", isDirectory: true)
  }

  /// A finished run, by id.
  func run(_ id: UUID, in root: URL) -> WorkflowRun? {
    history[root]?.first { $0.id == id }
  }

  /// Whether Dev may delete an artifact: a file in the run's own folder (screenshots, say, live in the project).
  static func canDelete(_ artifact: WorkflowRun.Artifact, of run: WorkflowRun) -> Bool {
    guard let output = run.output else { return false }
    return artifact.path.hasPrefix(output + "/")
  }

  /// Moves a finished run's folder (every file it made there) to the Trash and drops the run from the history.
  func deleteRun(_ id: UUID, in root: URL) throws {
    guard let run = run(id, in: root) else { return }
    if let output = run.output, FileManager.default.fileExists(atPath: output) {
      try FileManager.default.trashItem(at: URL(fileURLWithPath: output), resultingItemURL: nil)
    }
    history[root]?.removeAll { $0.id == id }
    logs[id] = nil
    saveHistory()
  }

  /// Moves one artifact of a finished run to the Trash.
  func deleteArtifact(_ artifact: WorkflowRun.Artifact, of id: UUID, in root: URL) throws {
    guard let index = history[root]?.firstIndex(where: { $0.id == id }) else { return }
    if FileManager.default.fileExists(atPath: artifact.path) {
      try FileManager.default.trashItem(at: artifact.url, resultingItemURL: nil)
    }
    history[root]![index].artifacts = history[root]![index].files.filter { $0.path != artifact.path }
    saveHistory()
  }

  /// The run's result archive: its zip when the workflow had a Result Archive step, else made now as a folder
  /// (release.sh bundle --no-zip: the files linked and the archives cloned, so Export only copies it on this Mac);
  /// nil, with the reason in `notice`, when it can't be made.
  func makeBundle(for id: UUID, in root: URL) async -> WorkflowRun.Artifact? {
    guard let run = run(id, in: root) else { return nil }
    if let bundle = run.bundle, FileManager.default.fileExists(atPath: bundle.path) { return bundle }
    guard let script = ReleaseRunner.scriptURL, let output = run.output else { return nil }
    var arguments = [script.path, "--project", root.path, "--output", output]
    if let version = run.version { arguments += ["--version", version] }
    if let build = run.buildNumber { arguments += ["--build", String(build)] }
    if let commit = run.commit { arguments += ["--commit", commit] }
    arguments += ["--no-zip", "bundle"]
    defer { exportProgress[id] = nil }
    let process = LineProcess("/bin/bash", arguments, directory: root)
    var made: [WorkflowRun.Artifact] = []
    var failure: String?
    do {
      for try await line in process.lines() {
        if let artifact = WorkflowRun.Artifact(marker: line, stepID: "bundle") { made.append(artifact) }
        if line.hasPrefix("::progress ") {
          let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
          if parts.count == 4, let done = Int(parts[1]), let total = Int(parts[2]) {
            exportProgress[id] = ExportProgress(done: done, total: total, file: parts[3])
          }
        }
        if line.hasPrefix("::fail ") { failure = line.split(separator: " ", maxSplits: 2).dropFirst(2).first.map(String.init) }
      }
    } catch {
      failure = error.localizedDescription
    }
    guard process.status == 0, !made.isEmpty else {
      notice = String(localized: "No result archive: \(failure ?? String(localized: "release.sh bundle failed")).")
      return nil
    }
    let sized = await Task.detached(priority: .utility) {
      made.map { file in
        var file = file
        file.size = WorkflowRun.Artifact.size(of: file.url)
        return file
      }
    }.value
    guard let index = history[root]?.firstIndex(where: { $0.id == id }) else { return nil }
    let paths = Set(sized.map(\.path))
    history[root]![index].artifacts = history[root]![index].files.filter { !paths.contains($0.path) } + sized
    saveHistory()
    return sized.first { $0.kind == "bundle" }
  }

  /// Keeps the newest 50 runs, and every older one that still has files (they go when the reader deletes them).
  private func trimHistory(_ root: URL) {
    guard var runs = history[root], runs.count > 50 else { return }
    var kept = 0
    runs = runs.filter { run in
      kept += 1
      return kept <= 50 || !run.files.isEmpty
    }
    history[root] = runs
  }

  // MARK: - History

  private static func hash(_ root: URL) -> String {
    SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private static var historyURL: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.v57.dev", isDirectory: true)
      .appendingPathComponent("Workflows/history.json")
  }

  private func loadHistory() {
    guard !LaunchOptions.isScreenshotMode, let url = Self.historyURL, let data = try? Data(contentsOf: url),
          let saved = try? JSONDecoder().decode([String: [WorkflowRun]].self, from: data)
    else { return }
    history = Dictionary(uniqueKeysWithValues: saved.map { (URL(fileURLWithPath: $0.key), $0.value) })
  }

  private func saveHistory() {
    // A screenshot or test launch keeps its runs to itself.
    guard !LaunchOptions.isScreenshotMode, let url = Self.historyURL else { return }
    let saved = Dictionary(uniqueKeysWithValues: history.map { ($0.key.path, $0.value) })
    Task.detached(priority: .background) {
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(saved).write(to: url, options: .atomic)
    }
  }
}

nonisolated extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The UTM machines runs use, shared by every window's store (each window has its own): which ones a run started, which
/// runs still have steps to come on each, and the shutdowns in progress.
final class RunMachines {
  static let shared = RunMachines()

  /// The machines a run started (by name), as they were then: shut down once no run still needs them, without looking
  /// them up again (the store's list was empty for a moment while UTM started another machine). One that was already
  /// running stays on.
  var started: [String: VirtualMachine] = [:]
  /// The runs with steps still to come on each machine (by name).
  var users: [String: Set<UUID>] = [:]
  /// Shutdowns in progress, by machine id: a step that wants the machine waits for its shutdown, then starts it again.
  var stopping: [String: Task<Void, Never>] = [:]

  /// The run `runID` needs `vmName` no more: when no other run does and a run started it, it shuts down (the guest
  /// is asked first), and a run that wants it meanwhile waits for that. The shutdown isn't the run's child task, so a
  /// cancelled run still shuts its machines down.
  func release(_ vmName: String, from runID: UUID, store: VMStore?) async {
    users[vmName]?.remove(runID)
    guard users[vmName]?.isEmpty ?? true else { return }
    users[vmName] = nil
    guard let store, let vm = started.removeValue(forKey: vmName) else { return }
    let shutdown = Task { @MainActor in await store.shutDown(vm) }
    stopping[vm.id] = shutdown
    await shutdown.value
    if stopping[vm.id] == shutdown { stopping[vm.id] = nil }
  }
}
