import Foundation
import SwiftUI
import Testing

@testable import DevApp

/// The sidebar's Approvals list: every agent request waiting, answerable in any order, and the workflow files whose
/// triggers wait for approval.
@MainActor
struct ApprovalsTests {
  @Test func answersAQueuedRequestAndKeepsTheOneOnScreen() {
    let agents = AgentBridge()
    let first = AgentBridge.Pending(id: "approvals-test-1", client: "Agent", summary: "edit", kind: "ask", payload: [:])
    let second = AgentBridge.Pending(id: "approvals-test-2", client: "Agent", summary: "edit", kind: "ask", payload: [:])
    let third = AgentBridge.Pending(id: "approvals-test-3", client: "Agent", summary: "edit", kind: "ask", payload: [:])
    agents.enqueue(first)
    agents.enqueue(second)
    agents.enqueue(third)
    #expect(agents.waiting.map(\.id) == [first.id, second.id, third.id])
    agents.answer(second.id, false)
    #expect(agents.pending?.id == first.id)
    #expect(agents.waiting.map(\.id) == [first.id, third.id])
    agents.answer(first.id, false)
    #expect(agents.pending?.id == third.id)
    agents.answer("unknown", true)
    #expect(agents.waiting.map(\.id) == [third.id])
  }

  /// The confirmation runs its action, then closes: Allow must not decline the request that comes next.
  @Test func closingAQuestionAnswersOnlyTheRequestItShowed() {
    let agents = AgentBridge()
    for id in ["close-test-1", "close-test-2", "close-test-3"] {
      agents.enqueue(AgentBridge.Pending(id: id, client: "Agent", summary: "edit", kind: "ask", payload: [:]))
    }
    let allowed = agents.questionShown
    agents.answer(true)
    allowed.wrappedValue = false
    #expect(agents.waiting.map(\.id) == ["close-test-2", "close-test-3"])
    #expect(agents.questionShown.wrappedValue)
    let cancelled = agents.questionShown
    cancelled.wrappedValue = false
    cancelled.wrappedValue = false
    #expect(agents.waiting.map(\.id) == ["close-test-3"])
  }

  @Test func oneWindowAnswersARequestTheLastActiveOnScreen() {
    let first = AgentBridge()
    let second = AgentBridge()
    defer {
      first.hide()
      second.hide()
    }
    #expect(AgentBridge.answering !== first && AgentBridge.answering !== second)
    first.show()
    second.show()
    #expect(AgentBridge.answering === second)
    first.show()  // the first window became active again
    #expect(AgentBridge.answering === first)
    first.hide()  // and closed
    #expect(AgentBridge.answering === second)
    second.hide()
    #expect(AgentBridge.answering !== second)
  }

  @Test func listsWorkflowFilesWithATriggerNobodyApproved() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "dev-approvals-\(UUID().uuidString)")
    let bare = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "dev-approvals-bare-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: bare)
    }
    let folder = Workflow.folder(in: root)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
    let triggered = #"{"name": "Nightly", "trigger": {"daily": "02:00"}, "steps": [{"id": "b", "name": "Build", "kind": "command", "command": "make"}]}"#
    let manual = #"{"name": "By Hand", "steps": [{"id": "b", "name": "Build", "kind": "command", "command": "make"}]}"#
    try Data(triggered.utf8).write(to: folder.appending(path: "nightly.json"))
    try Data(manual.utf8).write(to: folder.appending(path: "manual.json"))
    // A project without workflow files shows Dev's defaults (with triggers), which nobody wrote: not listed.
    let loaded = [root: Workflow.load(in: root), bare: Workflow.load(in: bare)]
    #expect(loaded[bare]?.contains { $0.trigger.isSet } == true)
    #expect(WorkflowStore.unapproved(in: loaded, roots: [root, bare]).map(\.workflow.id) == ["nightly"])
    // A project the sidebar no longer lists drops out.
    #expect(WorkflowStore.unapproved(in: loaded, roots: [bare]).isEmpty)
  }

  /// Projects share workflow ids (`release`): each project's file is its own row.
  @Test func sameWorkflowInTwoProjectsIsTwoRows() throws {
    let roots = (0..<2).map {
      URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "dev-approvals-\($0)-\(UUID().uuidString)")
    }
    defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
    let release = #"{"name": "Release", "trigger": {"tag": "v*"}, "steps": [{"id": "b", "name": "Build", "kind": "command", "command": "make"}]}"#
    for root in roots {
      try FileManager.default.createDirectory(at: Workflow.folder(in: root), withIntermediateDirectories: true)
      try Data(release.utf8).write(to: Workflow.url("release", in: root))
    }
    let loaded = Dictionary(uniqueKeysWithValues: roots.map { ($0, Workflow.load(in: $0)) })
    let rows = WorkflowStore.unapproved(in: loaded, roots: roots)
    #expect(rows.count == 2)
    #expect(Set(rows.map(\.id)).count == 2)
    #expect(Workflow.isSaved("release", in: roots[0]))
    #expect(!Workflow.isSaved("pull-request", in: roots[0]))
  }

  @Test func runsOfSeveralProjectsWaitToPublishTogether() async throws {
    let store = WorkflowStore(), first = URL(fileURLWithPath: "/tmp/first"), second = URL(fileURLWithPath: "/tmp/second")
    let one = Task { await store.ask(root: first, workflow: "Release", steps: ["GitHub Release"]) }
    while store.confirmations.count < 1 { await Task.yield() }
    let two = Task { await store.ask(root: second, workflow: "Release", steps: ["GitHub Release"]) }
    while store.confirmations.count < 2 { await Task.yield() }
    let asked = try #require(store.confirmation(for: second))
    store.answer(asked, true)
    // The dialog closing answers again, which must not reach the other project's question.
    store.answer(asked, false)
    #expect(await two.value)
    #expect(store.confirmations.map(\.root) == [first])
    store.answer(try #require(store.confirmation(for: first)), false)
    #expect(await one.value == false)
    #expect(store.confirmations.isEmpty)
  }
}
