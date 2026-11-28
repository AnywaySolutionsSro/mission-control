import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The New session panel's permission mode: remembered, sent with `startSession`, and
/// shown as a badge on sessions that do not ask through the rules engine.
@MainActor
struct PermissionModeUITests {
    @Test func theDefaultsStartAtTheRulesAndRememberAChoice() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        #expect(defaults.permissionMode == .rules)
        defaults.save(permissionMode: .bypass)
        #expect(defaults.permissionMode == .bypass)
        #expect(scratch.defaults.string(forKey: SessionDefaults.permissionModeKey) == "bypass")
        scratch.defaults.set("yolo", forKey: SessionDefaults.permissionModeKey)
        #expect(defaults.permissionMode == .rules)
    }

    @Test func aModelWithoutDefaultsUsesTheRulesAndRemembersNothing() {
        let model = AppModel(now: Fixtures.now)
        #expect(model.newSessionPermissionMode == .rules)
        model.newSessionPermissionMode = .acceptEdits
        #expect(model.sessionDefaults == nil)
    }

    @Test func thePanelStartsFromTheRememberedModeAndChoosingRemembersIt() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        defaults.save(permissionMode: .acceptEdits)
        let model = AppModel(now: Fixtures.now)
        model.useSessionDefaults(defaults)
        #expect(model.newSessionPermissionMode == .acceptEdits)

        PermissionModeSegment(model: model, mode: .bypass, isSelected: false).choose()
        #expect(model.newSessionPermissionMode == .bypass)
        #expect(defaults.permissionMode == .bypass)
        #expect(AppModel(now: Fixtures.now).newSessionPermissionMode == .rules)
    }

    @Test func submittingSendsTheChosenMode() {
        let sent = SentMessages()
        let model = AppModel(now: Fixtures.now)
        model.onSend = { sent.record($0) }
        model.apply(.projects(Fixtures.projects))
        model.beginNewSession()
        model.newSessionPermissionMode = .bypass
        model.newSessionPrompt = "Ship the release"
        model.submitNewSession()
        #expect(sent.all.last == .startSession(
            projectPath: "/Users/me/code/atelier", prompt: "Ship the release", permissionMode: .bypass))
        // The choice stays for the next session.
        model.beginNewSession()
        #expect(model.newSessionPermissionMode == .bypass)
    }

    @Test func theShellLoadsTheRememberedMode() throws {
        let rig = try ShellRig()
        SessionDefaults(defaults: rig.scratch.defaults).save(permissionMode: .acceptEdits)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.model.newSessionPermissionMode == .acceptEdits)
        shell.model.newSessionPermissionMode = .rules
        #expect(SessionDefaults(defaults: rig.scratch.defaults).permissionMode == .rules)
    }

    @Test func rowsCarryTheMode() {
        let session = SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Fixtures.now, task: nil,
            permissionMode: .acceptEdits)
        #expect(SessionRowModel(session).permissionMode == .acceptEdits)
    }

    @Test func onlyModesOtherThanTheRulesHaveABadge() {
        #expect(PermissionModeStyle.of(.rules).badge == nil)
        #expect(PermissionModeStyle.of(.acceptEdits).badge == "edits")
        #expect(PermissionModeStyle.of(.acceptEdits).tone == .accent)
        #expect(PermissionModeStyle.of(.bypass).badge == "bypass")
        #expect(PermissionModeStyle.of(.bypass).tone == .danger)
        #expect(PermissionModeStyle.of(.bypass).warning == "No approvals: the agent can run any command, push, delete.")
        #expect(PermissionMode.allCases.map { PermissionModeStyle.of($0).title }
            == ["Rules engine", "Accept edits", "Allow everything"])
        #expect(PermissionMode.allCases.filter { PermissionModeStyle.of($0).warning != nil } == [.bypass])
    }
}
