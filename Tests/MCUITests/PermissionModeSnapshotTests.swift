import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The New session panel in each permission mode, and the badges on sessions that do not
/// ask through the rules engine, in dark and light.
@MainActor
@Suite(.snapshots(record: .missing))
struct PermissionModeSnapshotTests {
    static let sheet = CGSize(width: 620, height: 640)
    static let badges = CGSize(width: 680, height: 500)

    @Test(arguments: PermissionMode.allCases)
    func newSessionSheet(_ mode: PermissionMode) {
        let model = Models.typical()
        model.beginNewSession()
        model.newSessionPrompt = "Polish the gallery grid spacing"
        model.newSessionPermissionMode = mode
        model.goToNewSessionStep(.permissions)
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-\(mode.rawValue)")
    }

    /// Each step as the keyboard reaches it: the current step in the accent, done steps
    /// with a check and their choice, later steps dimmed.
    @Test(arguments: [NewSessionStep.project, .permissions, .prompt])
    func newSessionStep(_ step: NewSessionStep) {
        let model = Models.typical()
        model.beginNewSession()
        model.goToNewSessionStep(step)
        if step == .prompt {
            model.newSessionPrompt = "Polish the gallery grid spacing"
        }
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-step-\(step.rawValue)")
    }

    /// A one-word prompt the host would refuse, explained under the prompt.
    @Test func newSessionPromptRefused() {
        let model = Models.typical()
        model.beginNewSession()
        model.newSessionPrompt = "purge"
        model.submitNewSession()
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-refused")
    }

    @Test func sessionBadges() {
        let sessions = [
            Fixtures.session("s-b7a1", project: "atelier", status: .working, age: 30, task: "Release 2.0", mode: .bypass),
            Fixtures.session("s-e3d2", project: "atelier", status: .idle, age: 300, task: "Tidy the docs", mode: .acceptEdits),
            Fixtures.session("s-r9c4", project: "atelier", status: .waitingOnMe, age: 90, task: "Fix the grid", mode: .rules),
        ]
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        let rows = sessions.map(SessionRowModel.init)
        let view = Canvas {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    SessionRow(model: model, row: row, isSelected: false)
                }
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        SidebarSessionRow(model: model, row: row, isSelected: false, isExpanded: true)
                    }
                }
                .frame(width: 280)
            }
        }
        assertAppearances(of: view, size: Self.badges, named: "badges")
    }
}

extension Fixtures {
    static func session(
        _ id: String, project: String, status: SessionStatus, age: TimeInterval, task: String?, mode: PermissionMode
    ) -> SessionInfo {
        let base = session(id, project: project, status: status, age: age, task: task)
        return SessionInfo(
            id: base.id, name: base.name, projectPath: base.projectPath, status: base.status,
            lastActivity: base.lastActivity, task: base.task, agent: base.agent, permissionMode: mode)
    }
}
