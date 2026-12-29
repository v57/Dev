//
//  WorkflowsView.swift
//  Dev
//

import Foundation
import ComponentKit
import DevDesktop
import DevRunners
import SwiftUI

/// The Workflows tab: a project's CI. Left, its workflows and their runs, and
/// the release history (every run that made files); middle, the steps of the
/// selected run (or of the workflow, before it ran) and the files it made, by
/// platform; right, the selected step — where it runs, what it runs, and its
/// log. Every edit is written to `.dev/workflows`, which agents edit over MCP too.
struct WorkflowsView: View {
  let root: URL
  let projectName: String

  @Environment(WorkflowStore.self) private var store
  @Environment(VMStore.self) private var vms
  @State private var workflowID: String?
  @State private var runID: UUID?
  @State private var stepID: String?
  @State private var version = ""
  @State private var confirmingRun: Workflow?
  @State private var editing: Workflow?
  @State private var saveError: String?
  @State private var releaseConfig: ReleaseConfig?
  @State private var showsReleaseSettings = false
  @State private var isDetecting = false
  @State private var showsAddStep = false
  @State private var deletingRun: WorkflowRun?

  var body: some View {
    let list = store.workflows(for: root)
    let workflow = list.first { $0.id == workflowID } ?? list.first
    KitWindowLayout {
      sidebar(list, selected: workflow)
        .frame(width: 240)
        .kitPane(.secondary)
      if let workflow {
        steps(workflow)
          .frame(maxWidth: .infinity)
          .kitPane()
        inspector(workflow)
          .frame(width: 310)
      } else {
        EmptyState(systemImage: "shippingbox", title: "No Workflows")
          .kitPane()
      }
    }
    .toolbar {
      KitToolbarItem(placement: .primaryAction) {
        ToolGroup {
          if store.isRunning(root) {
            Button("Stop", systemImage: "stop.fill", role: .destructive) { store.cancel(root) }
              .kitHelp("Stop", meta: "Stop the run in flight", systemImage: "stop.fill")
          } else if let workflow {
            // Short, so it never crowds the project's tabs in the toolbar's centre.
            Button("Run", systemImage: "play.fill") {
              if workflow.steps.contains(where: \.publishes) { confirmingRun = workflow } else { start(workflow, confirmed: false) }
            }
            .kitHelp("Run", meta: "Run \(workflow.name) now", systemImage: "play.fill")
            .disabled(releaseConfig == nil && workflow.steps.contains { $0.kind != .command })
          }
        }
      }
    }
    .task(id: root) {
      releaseConfig = ReleaseConfig.load(from: root)
      store.reload(root)
      if vms.machines.isEmpty { await vms.refresh() }
      // Design checks: Release Settings for the project as detected, never saved.
      if LaunchOptions.isScreenshotMode, LaunchOptions.open == "releaseSettings" {
        if releaseConfig == nil { releaseConfig = await ReleaseConfig.detect(in: root) }
        showsReleaseSettings = true
      }
      if LaunchOptions.isScreenshotMode, LaunchOptions.open == "editWorkflow" {
        editing = store.workflows(for: root).first
      }
    }
    .kitConfirmation(
      "Run \(confirmingRun?.name ?? "")?",
      isPresented: Binding(get: { confirmingRun != nil }, set: { if !$0 { confirmingRun = nil } }),
      message: "This run publishes: \(confirmingRun?.steps.filter(\.publishes).map(\.name).joined(separator: ", ") ?? ""). It sends the build outside this Mac.",
      systemImage: "paperplane", confirm: "Run", role: nil
    ) {
      if let workflow = confirmingRun { start(workflow, confirmed: true) }
    }
    // Cancel (or Escape) doesn't publish.
    .kitConfirmation(
      "\(store.confirmation(for: root)?.workflowName ?? "") wants to publish",
      isPresented: Binding(
        get: { store.confirmation(for: root) != nil },
        set: { if !$0, let c = store.confirmation(for: root) { store.answer(c, false) } }),
      message: "Started by \(store.confirmation(for: root)?.startedBy ?? "you"). Next: \(store.confirmation(for: root)?.steps.joined(separator: ", ") ?? "").",
      systemImage: "paperplane", confirm: "Publish", role: nil
    ) {
      if let c = store.confirmation(for: root) { store.answer(c, true) }
    }
    .kitNotice(
      store.notice ?? "", isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.notice = nil } }),
      systemImage: "info.circle", hue: .accent)
    .kitNotice(
      saveError ?? "", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } }))
    .kitSheet(isPresented: $showsReleaseSettings) {
      ReleaseSettingsSheet(config: releaseConfig ?? ReleaseConfig()) { edited in
        do {
          try edited.save(to: root)
          releaseConfig = edited
        } catch {
          saveError = error.localizedDescription
        }
      }
    }
    .kitSheet(item: $editing) { workflow in
      WorkflowSettingsSheet(workflow: workflow) { edited in
        save(edited)
      } onDelete: {
        store.delete(workflow.id, in: root)
        workflowID = nil
      }
    }
  }

  /// The reader's own run: running it from here approves the workflow as shown.
  private func start(_ workflow: Workflow, confirmed: Bool) {
    store.approve(workflow, in: root)
    store.start(workflow, in: root, version: version, confirmedPublishing: confirmed)
    KitSound.play(.start)
    runID = store.active[root]?.id
  }

  private func save(_ workflow: Workflow) {
    do { try store.save(workflow, in: root) } catch { saveError = error.localizedDescription }
  }

  // MARK: - Left: workflows and runs

  /// A row of the left list: a workflow, or one of its runs.
  private nonisolated enum Pick: Hashable, Sendable {
    case workflow(String)
    case run(UUID)
    /// A run picked in the release history (it may be another workflow's).
    case release(UUID)
  }

  /// The release history's row is the one selected, not the workflow's run row.
  @State private var pickedRelease = false

  /// The list holds two marks: the run the middle shows is selected, its workflow is current (selected itself
  /// before it ever ran).
  private func pick(_ selected: Workflow?) -> Binding<Pick?> {
    Binding(
      get: {
        guard let selected else { return nil }
        if let run = currentRun(selected) { return pickedRelease ? .release(run.id) : .run(run.id) }
        return .workflow(selected.id)
      },
      set: { pick in
        pickedRelease = false
        switch pick {
        case .workflow(let id):
          workflowID = id
          runID = nil
          stepID = nil
        case .run(let id):
          runID = id
        case .release(let id):
          if let run = store.runs(for: root).first(where: { $0.id == id }), run.workflowID != workflowID {
            workflowID = run.workflowID
            stepID = nil
          }
          runID = id
          pickedRelease = true
        case nil:
          break
        }
      })
  }

  private func sidebar(_ list: [Workflow], selected: Workflow?) -> some View {
    KitList(selection: pick(selected)) {
      KitSection(
        "Workflows", meta: String(localized: "\(list.count) workflows"),
        systemImage: "play", hue: .blue
      ) {
        ForEach(list) { workflow in
          SidebarRow(value: Pick.workflow(workflow.id), workflow.name, subtitle: workflow.trigger.summary) {
            EmptyView()
          }
          .isCurrent(selected?.id == workflow.id)
          .kitContextMenu {
            Button("Edit…", systemImage: "pencil") { editing = workflow }
            Button("Duplicate", systemImage: "plus.square.on.square") {
              var copy = workflow
              copy.id = workflow.id + "-copy"
              copy.name = workflow.name + " Copy"
              save(copy)
            }
          }
        }
      } accessory: {
        Button("New Workflow…", systemImage: "plus") {
          let id = "workflow-\(Int(Date().timeIntervalSince1970))"
          editing = Workflow(id: id, name: "New Workflow", steps: [
            Workflow.Step(id: "build", name: "Build", kind: .release, releaseStep: "build"),
          ])
        }
        .kitHelp("New Workflow", systemImage: "plus")
      }
      if let selected {
        let runs = store.runs(for: root).filter { $0.workflowID == selected.id }
        KitSection(
          "Runs", meta: runs.isEmpty ? String(localized: "None yet") : String(localized: "\(runs.count) runs"),
          systemImage: "clock", hue: .gray, status: runs.first?.state == .running ? .working : .idle
        ) {
          if runs.isEmpty {
            Text("Runs show here when a workflow starts.")
              .kitFont(.caption)
              .padding(.horizontal, 6)
              .padding(.bottom, 4)
          }
          ForEach(runs) { run in
            SidebarRow(
              value: Pick.run(run.id),
              run.title.isEmpty ? run.startedAt.formatted(date: .abbreviated, time: .shortened) : run.title,
              systemImage: "play", hue: .gray, status: Self.status(for: run.state)
            )
            .subtitle {
              Text(runNote(run)).foregroundStyle(run.state == .failed ? AnyShapeStyle(Hue.red.text) : AnyShapeStyle(.kitSecondary))
            }
            .kitContextMenu { runMenu(run) }
          }
        }
      }
      let releases = store.runs(for: root).filter { !$0.files.isEmpty }
      if !releases.isEmpty {
        KitSection(
          "Releases", meta: String(localized: "\(releases.count) runs with files"),
          systemImage: "shippingbox", hue: .green
        ) {
          ForEach(releases) { run in
            SidebarRow(
              value: Pick.release(run.id), releaseTitle(run), systemImage: "shippingbox", hue: .green,
              status: Self.status(for: run.state)
            )
            .subtitle { Text(releaseNote(run)).foregroundStyle(.kitSecondary) }
            .kitContextMenu { runMenu(run) }
          }
        }
      }
    }
    .kitConfirmation(
      "Delete this run?",
      isPresented: Binding(get: { deletingRun != nil }, set: { if !$0 { deletingRun = nil } }),
      message: "Its folder and every file in it (\(deletingRun?.totalSize.byteString ?? "")) go to the Trash, and the run leaves the history.",
      systemImage: "trash", confirm: "Delete Run"
    ) {
      guard let run = deletingRun else { return }
      do {
        try store.deleteRun(run.id, in: root)
        if runID == run.id { runID = nil }
      } catch {
        saveError = error.localizedDescription
      }
    }
  }

  @ViewBuilder
  private func runMenu(_ run: WorkflowRun) -> some View {
    if let output = run.output, FileManager.default.fileExists(atPath: output) {
      KitOpenWithRow([
        .fileManager(
          revealing: [URL(fileURLWithPath: output)],
          preview: "Shows this run's folder in \(KitDesktop.fileManagerName).")
      ])
    }
    if run.state != .running {
      Button("Delete Run…", systemImage: "trash", role: .destructive) { deletingRun = run }
        .kitMenuPreview("Moves this run's folder and its files to the Trash and takes the run off the history. It asks first.")
    }
  }

  /// "Release 0.1 (136)".
  private func releaseTitle(_ run: WorkflowRun) -> String {
    var title = run.workflowName
    if let version = run.version { title += " \(version)" }
    if let build = run.buildNumber { title += " (\(build))" }
    return title
  }

  /// "macOS · iOS · Windows · 412 MB · 29 Oct".
  private func releaseNote(_ run: WorkflowRun) -> String {
    var parts = run.platforms.map(\.title)
    if run.totalSize > 0 { parts.append(run.totalSize.byteString) }
    parts.append(run.startedAt.formatted(date: .abbreviated, time: .omitted))
    return parts.joined(separator: " · ")
  }

  private func runNote(_ run: WorkflowRun) -> String {
    switch run.state {
    case .running: return String(localized: "Running · \(run.commit ?? "")")
    case .failed:
      let step = run.steps.first { $0.state == .failed }
      return String(localized: "Failed · \(step?.name ?? "") · \(run.startedAt.formatted(date: .abbreviated, time: .omitted))")
    case .passed: return String(localized: "Passed · \(run.startedAt.formatted(date: .abbreviated, time: .omitted))")
    case .cancelled: return String(localized: "Cancelled · \(run.startedAt.formatted(date: .abbreviated, time: .omitted))")
    }
  }

  /// A run's state as the kit's work status: its live icon carries it.
  static func status(for state: WorkflowRun.State) -> WorkStatus {
    switch state {
    case .running: .working
    case .passed: .done
    case .failed: .failed
    case .cancelled: .paused()
    }
  }

  /// A step's state as the kit's work status.
  static func status(for state: WorkflowRun.StepState) -> WorkStatus {
    switch state {
    case .waiting: .idle
    case .running: .working
    case .passed: .done
    case .failed: .failed
    case .skipped: .paused()
    }
  }

  static func color(for state: WorkflowRun.State) -> Color {
    switch state {
    case .running: return .accentColor
    case .passed: return .green
    case .failed: return .red
    case .cancelled: return .secondary
    }
  }

  /// The run on screen: the one picked, else the one in flight, else none.
  private func currentRun(_ workflow: Workflow) -> WorkflowRun? {
    let runs = store.runs(for: root).filter { $0.workflowID == workflow.id }
    if let runID, let run = runs.first(where: { $0.id == runID }) { return run }
    if let active = store.active[root], active.workflowID == workflow.id { return active }
    return runs.first
  }

  // MARK: - Middle: steps

  private func steps(_ workflow: Workflow) -> some View {
    let run = currentRun(workflow)
    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 10) {
        if releaseConfig == nil, workflow.steps.contains(where: { $0.kind != .command }) {
          Banner(
            "This project has no release.env yet.", message: "release.sh steps need one.",
            systemImage: "exclamationmark.triangle", hue: .orange
          ) {
            Button(isDetecting ? "Reading the project…" : "Set Up Release") {
              Task {
                isDetecting = true
                let detected = await ReleaseConfig.detect(in: root)
                isDetecting = false
                try? detected.save(to: root)
                releaseConfig = detected
                showsReleaseSettings = true
              }
            }
            .disabled(isDetecting)
          }
          .padding([.horizontal, .top], -KitMetrics.gutter)
          .padding(.bottom, 4)
        }
        // A workflow from the repository or an agent starts on its own only once the reader approved its steps. Dev's
        // own suggestion (no file yet) asks nobody's approval: its trigger is simply off until the reader turns it on,
        // and it isn't in the sidebar's Approvals.
        if workflow.trigger.isSet, !store.isApproved(workflow, in: root), !Workflow.isSaved(workflow.id, in: root) {
          Banner(
            "\(workflow.trigger.summary) doesn't start this suggested workflow yet.",
            message: "Dev suggests it from what the project has. Turn it on to let its trigger start it.",
            systemImage: "lightbulb", hue: .gray
          ) {
            Button("Turn On") { store.approve(workflow, in: root) }
          }
          .padding([.horizontal, .top], -KitMetrics.gutter)
          .padding(.bottom, 4)
        } else if workflow.trigger.isSet, !store.isApproved(workflow, in: root) {
          Banner(
            "\(workflow.trigger.summary) is off until you approve this workflow.",
            message: "It came from the project's files or an agent. Check its steps below; a change to its file needs approving again.",
            systemImage: "checkmark.shield", hue: .orange
          ) {
            Button("Approve") { store.approve(workflow, in: root) }
          }
          .padding([.horizontal, .top], -KitMetrics.gutter)
          .padding(.bottom, 4)
        }
        HStack {
          Text(run.map { "\(workflow.name) \($0.version ?? "")" } ?? workflow.name)
            .kitFont(.title1)
            .lineLimit(1)
          Spacer()
          Button("Edit…") { editing = workflow }
          Button("Release Settings…") { showsReleaseSettings = true }
            .disabled(releaseConfig == nil)
            .kitHelp("Release Settings", meta: "The project's release.env: scheme, signing, notarization, GitHub and App Store Connect")
        }
        .buttonStyle(.kit)
        if run == nil || run?.state != .running {
          TextField("Version", text: $version, prompt: Text("Version for the next run (empty reads the project's)"))
            .kitField()
            .frame(maxWidth: 380)
            .help("Passed to release.sh as --version; empty reads release.env's VERSION, else MARKETING_VERSION")
        }
        HStack(spacing: 6) {
          if let run {
            if let build = run.buildNumber {
              Chip("Build \(build) = commit count", hue: .accent)
                .help("git rev-list --count HEAD")
            }
            if let commit = run.commit { Chip(Text(commit).monospaced(), style: .quiet) }
            Chip("Started by \(run.startedBy)")
            if let finished = run.finishedAt {
              Chip("\(finished.timeIntervalSince(run.startedAt).clock)")
            }
          } else {
            Chip(workflow.trigger.summary)
            Chip("\(workflow.steps.count) steps")
          }
        }
      }
      .padding(16)

      List {
        ForEach(Array(stages(workflow).enumerated()), id: \.offset) { _, stage in
          if stage.count == 1, let step = stage.first {
            stepRow(step, run: run)
          } else {
            VStack(alignment: .leading, spacing: 2) {
              Text("At the same time")
                .kitFont(.caption)
                .padding(.horizontal, 6)
              ForEach(stage) { step in stepRow(step, run: run) }
            }
            .padding(2)
            .background(.kitField, in: RoundedRectangle(cornerRadius: KitMetrics.radiusLarge, style: .continuous))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
          }
        }
        .onMove { from, to in move(workflow, from: from, to: to) }
        Button("Add Step", systemImage: "plus") { showsAddStep = true }
        .kitMenu(isPresented: $showsAddStep) {
          ForEach(ReleaseStep.allCases) { step in
            Button(step.title) { add(Workflow.Step(id: uniqueID(step.rawValue, in: workflow), name: step.title, kind: .release, releaseStep: step.rawValue), to: workflow) }
          }
          Divider()
          // An archive for another platform: on this Mac (iOS, tvOS, visionOS, Android), or on the VM of its system.
          ForEach([ReleasePlatform.macos, .ios, .tvos, .visionos, .android]) { platform in
            Button("Archive for \(platform.title)", systemImage: platform.systemImage) {
              add(archiveStep(platform, runner: "mac", in: workflow), to: workflow)
            }
          }
          ForEach(vms.machines) { vm in
            let platform: ReleasePlatform = (VMSettings.load(vm.id).system ?? vm.guessedSystem) == .windows ? .windows : .linux
            Button("Archive for \(platform.title) on \(vm.name)", systemImage: platform.systemImage) {
              add(archiveStep(platform, runner: "vm:" + vm.name, in: workflow), to: workflow)
            }
          }
          Divider()
          Button("Screenshots", systemImage: "camera") { add(Workflow.Step(id: uniqueID("screenshots", in: workflow), name: "Screenshots", kind: .screenshots), to: workflow) }
          Button("Command on This Mac", systemImage: "laptopcomputer") { add(Workflow.Step(id: uniqueID("command", in: workflow), name: "Command", kind: .command, command: "swift test"), to: workflow) }
          ForEach(vms.machines) { vm in
            Button("Command on \(vm.name)", systemImage: "desktopcomputer") {
              add(Workflow.Step(id: uniqueID("vm", in: workflow), name: "Test on \(vm.name)", kind: .command,
                                command: VMRunner.defaultCommand(for: root, system: VMSettings.load(vm.id).system ?? vm.guessedSystem),
                                runner: "vm:" + vm.name, parallel: true), to: workflow)
            }
          }
        }
        .buttonStyle(.kitPlain)
        .foregroundStyle(Hue.accent.text)
        .fixedSize()
        .padding(.vertical, 6)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        if let run, !run.files.isEmpty {
          RunArtifacts(run: run, root: root) { runID = nil }
            .padding(.top, 10)
            .padding(.horizontal, 8)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)

      StatusBar {
        Text("Defined in")
        Text(".dev/workflows/\(workflow.id).json")
          .kitFont(.mono)
          .foregroundStyle(.kitLabel)
        Text("· edited here or by an agent through MCP")
        Spacer()
        Button("Show File") {
          let url = Workflow.url(workflow.id, in: root)
          if FileManager.default.fileExists(atPath: url.path) {
            KitDesktop.reveal([url])
          } else {
            save(workflow)
            KitDesktop.reveal([url])
          }
        }
        .buttonStyle(.kitPlain)
        .foregroundStyle(Hue.accent.text)
      }
      .foregroundStyle(.kitSecondary)
    }
  }

  private func stages(_ workflow: Workflow) -> [[Workflow.Step]] {
    var stages: [[Workflow.Step]] = []
    for step in workflow.steps {
      if step.parallel, !stages.isEmpty { stages[stages.count - 1].append(step) } else { stages.append([step]) }
    }
    return stages
  }

  private func stepRow(_ step: Workflow.Step, run: WorkflowRun?) -> some View {
    let state = run?.steps.first { $0.id == step.id }
    return Button {
      stepID = step.id
    } label: {
      LaneItem(
        step.name, subtitle: state?.note ?? state?.jobRunners ?? step.runnerTitle, subtitleHue: state?.state == .failed ? .red : nil,
        isSelected: isSelectedStep(step)
      ) {
        let stepState = state?.state ?? .waiting
        LiveIcon(systemImage: stepState.systemImage, hue: stepState.hue, status: stepState.status, size: 22)
      }
      .overlay(alignment: .trailing) {
        if let duration = state?.duration {
          Count(duration.clock).padding(.trailing, 8)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .listRowBackground(Color.clear)
    .listRowSeparator(.hidden)
    .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
  }

  /// The step the inspector shows: the picked one, else the first.
  private func isSelectedStep(_ step: Workflow.Step) -> Bool {
    guard let stepID else {
      return store.workflows(for: root).first { $0.steps.contains(step) }?.steps.first == step
    }
    return stepID == step.id
  }

  // MARK: - Right: the step

  @ViewBuilder
  private func inspector(_ workflow: Workflow) -> some View {
    let step = workflow.steps.first { $0.id == stepID } ?? workflow.steps.first
    let run = currentRun(workflow)
    if let step, let index = workflow.steps.firstIndex(of: step) {
      KitInspector(width: nil) {
        InspectorHeader(
          step.name, meta: [String(localized: "Step \(index + 1) of \(workflow.steps.count)"), step.runnerTitle],
          systemImage: step.kind == .command ? "terminal" : "hammer",
          status: run.flatMap { $0.steps.first { $0.id == step.id } }.map { Self.status(for: $0.state) } ?? .idle)
        FormCard {
          FormRow("Name", systemImage: "character.cursor.ibeam", hue: .gray,
                  field: TextField("Name", text: binding(workflow, index, \.name)))
          if step.kind == .release, step.releaseStep.flatMap(ReleaseStep.init)?.takesPlatform == true {
            FormRow(
              "Platform", help: step.platform == nil ? "release.env's PLATFORM" : nil,
              systemImage: step.releasePlatform?.systemImage ?? "square.stack", hue: .blue
            ) {
              KitPicker(
                "Platform",
                selection: Binding(
                  get: { step.platform ?? "" },
                  set: { value in update(workflow) { $0.steps[index].platform = value.isEmpty ? nil : value } }),
                options: [("Default", "")] + ReleasePlatform.allCases.map { ("\($0.title)", $0.rawValue) })
            }
          }
          FormRow("Runs On", help: "\(step.runnerTitle)", systemImage: "laptopcomputer", hue: .gray) {
            KitPicker("Runs On", selection: binding(workflow, index, \.runner), segments: runners(for: step))
          }
          if step.hubRequirement != nil {
            FormRow("Shards", help: "Jobs on separate runners; dev-shard swift test splits a package's tests",
                    systemImage: "square.split.2x1", hue: .orange) {
              Stepper(
                "\(step.jobCount)",
                value: Binding(
                  get: { step.jobCount },
                  set: { value in update(workflow) { $0.steps[index].shards = value > 1 ? value : nil } }),
                in: 1...64)
            }
          }
          if step.kind == .command {
            // A script: Return starts a new line, and no smart quotes.
            FormRow("Command", systemImage: "apple.terminal", hue: .green) { EmptyView() }
              .detail {
                KitLineEditor(
                  text: Binding(
                    // The store's value, not this body's copy: the editor reads it back between keys, before a new body.
                    get: { store.workflows(for: root).first { $0.id == workflow.id }?.steps[safe: index]?.command ?? "" },
                    set: { value in update(workflow) { $0.steps[index].command = value } }),
                  placeholder: "swift test")
                .accessibilityLabel("Command")
              }
          } else {
            // Copied from its menu, not selected: selectable text (AppKit's) as a row's labelled field crashed Dev when
            // an accessibility client read it as the page went away (SwiftUI asked the text for its label, which asked
            // SwiftUI back, until the stack overflowed; an agent listing elements, 2026-11-23).
            FormRow("Command", systemImage: "apple.terminal", hue: .green, field: Text(step.commandLine)
              .kitFont(.mono)
              .frame(maxWidth: .infinity, alignment: .leading)
              .kitContextMenu {
                Button("Copy Command", systemImage: "doc.on.doc") { KitPasteboard.copy(step.commandLine) }
              })
          }
          FormRow("Run at the same time as the step before", systemImage: "arrow.left.and.right", hue: .gray) {
            Toggle("Run at the same time as the step before", isOn: binding(workflow, index, \.parallel))
              .labelsHidden()
              .toggleStyle(.kitSwitch)
          }
          .disabled(index == 0)
          FormRow("Keep going when a step fails", systemImage: "arrow.triangle.branch", hue: .orange) {
            Toggle("Keep going when a step fails", isOn: Binding(
              get: { workflow.continueOnFailure },
              set: { value in update(workflow) { $0.continueOnFailure = value } }))
              .labelsHidden()
              .toggleStyle(.kitSwitch)
          }
        }
        if step.hubRequirement != nil {
          let runners = Runners.shared
          FormCard(
            "Hub Runners",
            footer: runners.status == .off
              ? "Turn on runners in Settings ▸ Runners." : runners.runners.isEmpty ? "No runners on the hub." : nil
          ) {
            RunnerRows(runners: runners.runners)
          }
        }
        if let run, let state = run.steps.first(where: { $0.id == step.id }), let jobs = state.jobs, !jobs.isEmpty {
          // A Hub step: a block per job, with the runner that took it and its own live log
          RunBlocks {
            ForEach(jobs) { job in
              RunBlock(
                [job.title, job.runner ?? job.note].compactMap { $0 }.joined(separator: " · "),
                command: step.commandLine, status: Self.status(for: job.state), duration: job.duration?.clock,
                output: ((store.logs[run.id]?[step.id] ?? []) + (store.logs[run.id]?[job.id] ?? []))
                  .suffix(400).joined(separator: "\n"))
            }
          }
        } else if let run, let state = run.steps.first(where: { $0.id == step.id }) {
          let lines = store.logs[run.id]?[step.id] ?? state.logTail
          RunBlocks {
            RunBlock(
              step.name, command: step.commandLine, status: Self.status(for: state.state),
              duration: state.duration?.clock, output: lines.suffix(400).joined(separator: "\n"))
          }
        }
        Button("Remove Step", role: .destructive) {
          update(workflow) { $0.steps.remove(at: index) }
          stepID = nil
        }
        .buttonStyle(.kit)
        .disabled(store.isRunning(root))
      }
    } else {
      EmptyState(systemImage: "list.bullet", title: "No Steps").kitPane(.secondary)
    }
  }

  // MARK: - Editing

  private func update(_ workflow: Workflow, _ change: (inout Workflow) -> Void) {
    var edited = workflow
    change(&edited)
    save(edited)
  }

  private func binding<Value>(_ workflow: Workflow, _ index: Int, _ path: WritableKeyPath<Workflow.Step, Value>) -> Binding<Value> {
    Binding(
      get: { workflow.steps[index][keyPath: path] },
      set: { value in update(workflow) { $0.steps[index][keyPath: path] = value } })
  }

  private func add(_ step: Workflow.Step, to workflow: Workflow) {
    update(workflow) { $0.steps.append(step) }
    stepID = step.id
  }

  private func move(_ workflow: Workflow, from: IndexSet, to: Int) {
    // Stages are rows; moving a row moves its steps.
    var stages = stages(workflow)
    stages.move(fromOffsets: from, toOffset: to)
    update(workflow) { edited in
      edited.steps = stages.enumerated().flatMap { _, stage in
        stage.enumerated().map { offset, step in
          var step = step
          step.parallel = offset > 0
          return step
        }
      }
    }
  }

  /// Where a step can run: this Mac, and a command also on each VM (a VM that has gone keeps its row).
  private func runners(for step: Workflow.Step) -> [KitSegment<String>] {
    var runners = [KitSegment(DevDesktop.thisComputer, value: "mac", systemImage: "laptopcomputer")]
    guard step.kind == .command || step.releasePlatform?.buildSystem != nil else { return runners }
    // Commands also on the Hub's runners: any, or only Macs or Linux machines
    if step.kind == .command {
      runners += [
        KitSegment("Hub Runners", value: "hub", systemImage: "point.3.connected.trianglepath.dotted"),
        KitSegment("Hub Macs", value: "hub:macos", systemImage: "point.3.connected.trianglepath.dotted"),
        KitSegment("Hub Linux", value: "hub:linux", systemImage: "point.3.connected.trianglepath.dotted"),
      ]
      if step.hubRequirement != nil, !["hub", "hub:macos", "hub:linux"].contains(step.runner) {
        runners.append(KitSegment(step.runnerTitle, value: step.runner, systemImage: "point.3.connected.trianglepath.dotted"))
      }
    }
    runners += vms.machines.map { KitSegment("\($0.name) (VM)", value: "vm:" + $0.name, systemImage: "desktopcomputer") }
    if let name = step.vmName, !vms.machines.contains(where: { $0.name == name }) {
      runners.append(KitSegment("\(name) (VM)", value: step.runner, systemImage: "desktopcomputer"))
    }
    // A build machine over SSH, set in the workflow's file (`ssh:user@address:port`).
    if step.sshHost != nil, step.kind == .release {
      runners.append(KitSegment(step.runnerTitle, value: step.runner, systemImage: "network"))
    }
    return runners
  }

  /// An archive step for a platform; one that follows another archive runs with it (the VMs build at once).
  private func archiveStep(_ platform: ReleasePlatform, runner: String, in workflow: Workflow) -> Workflow.Step {
    let follows = workflow.steps.last.map { $0.releaseStep == ReleaseStep.archive.rawValue && $0.runsOnVM } ?? false
    return Workflow.Step(
      id: uniqueID("archive-\(platform.rawValue)", in: workflow), name: "Archive · \(platform.title)", kind: .release,
      releaseStep: ReleaseStep.archive.rawValue, platform: platform.rawValue, runner: runner,
      parallel: follows && runner != "mac")
  }

  private func uniqueID(_ base: String, in workflow: Workflow) -> String {
    var id = base
    var n = 2
    while workflow.steps.contains(where: { $0.id == id }) {
      id = "\(base)-\(n)"
      n += 1
    }
    return id
  }
}

/// A step's state in its live icon: done, running, failed, skipped, or waiting (the kit's bare dashed circle, before
/// the step's first run).
extension WorkflowRun.StepState {
  var systemImage: String {
    switch self {
    case .passed: "checkmark"
    case .failed: "xmark"
    case .running, .waiting: "hammer"
    case .skipped: "arrow.uturn.forward"
    }
  }

  var hue: Hue {
    switch self {
    case .passed: .green
    case .failed: .red
    case .skipped: .gray
    case .running, .waiting: .accent
    }
  }

  var status: WorkStatus {
    switch self {
    case .passed: .done
    case .failed: .failed
    case .running: .working
    case .skipped: .paused()
    case .waiting: .waiting
    }
  }
}

/// A workflow's name and triggers, and its deletion.
struct WorkflowSettingsSheet: View {
  @State var workflow: Workflow
  let onSave: (Workflow) -> Void
  let onDelete: () -> Void
  @Environment(\.kitDismiss) private var dismiss

  init(workflow: Workflow, onSave: @escaping (Workflow) -> Void, onDelete: @escaping () -> Void) {
    _workflow = State(initialValue: workflow)
    self.onSave = onSave
    self.onDelete = onDelete
  }

  var body: some View {
    KitSheet(title: "Workflow", meta: "Saved to .dev/workflows/\(workflow.id).json", systemImage: "shippingbox") {
      FormCard {
        FormRow("Name", systemImage: "character.cursor.ibeam", hue: .gray, field: TextField("Name", text: $workflow.name))
      }
      FormCard(
        "Runs on its own",
        footer: "Dev checks these while it is open: there is no server, so nothing runs while the Mac sleeps or Dev is quit."
      ) {
        trigger("Every commit on branch", "arrow.triangle.branch", \.trigger.branch, "main")
        trigger("New tags matching", "tag", \.trigger.tag, "v*")
        trigger("Every day at", "clock", \.trigger.daily, "02:00")
      }
    } footer: {
      Button("Delete Workflow", role: .destructive) {
        onDelete()
        dismiss()
      }
      Spacer()
      Button("Cancel") { dismiss() }
        .keyboardShortcut(.cancelAction)
      Button("Save") {
        onSave(workflow)
        dismiss()
      }
      .buttonStyle(.kitPrimary)
      .keyboardShortcut(.defaultAction)
      .disabled(workflow.name.trimmingCharacters(in: .whitespaces).isEmpty)
    }
  }

  private func trigger(
    _ title: String, _ systemImage: String, _ path: WritableKeyPath<Workflow, String?>, _ prompt: String
  ) -> some View {
    GroupRow(title) {
      TextField(title, text: optional(path), prompt: Text(prompt))
        .labelsHidden()
        .kitField()
        .frame(width: 160)
    }
  }

  private func optional(_ path: WritableKeyPath<Workflow, String?>) -> Binding<String> {
    Binding(get: { workflow[keyPath: path] ?? "" }, set: { workflow[keyPath: path] = $0.isEmpty ? nil : $0 })
  }
}
