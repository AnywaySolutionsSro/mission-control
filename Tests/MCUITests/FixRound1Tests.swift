import AppKit
import Foundation
import MCHost
import MCProtocol
import ServiceManagement
import Testing
import UserNotifications
@testable import MCUI

/// Task 10 review, round 1: I1, I2, M3, M4, M6.
@MainActor
@Suite(.serialized)
struct FixRound1Tests {
    // MARK: I1 — Approve only for a command the notification shows in full

    let center = FakeNotificationCenter()
    let sent = SentMessages()

    func post(_ record: DecisionRecord) async throws -> UNNotificationRequest {
        let model = Models.typical()
        model.show(.sessions)
        let router = NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {})
        await router.handle(.event(seq: 70, .decisionCreated(record)))
        return try #require(center.added.last)
    }

    @Test func aShortBashCommandIsShownInFullAndCanBeApproved() async throws {
        let record = Fixtures.decision(50, session: "s-7f3a", headline: "demo · Bash: swift test", detail: "swift test", age: 1)
        let request = try await post(record)
        #expect(request.content.categoryIdentifier == "DECISION")
        #expect(request.content.body == "demo · Bash: swift test\nswift test")
    }

    @Test func aLongProjectNameStillShowsTheWholeCommand() async throws {
        let project = String(repeating: "very-long-project-name-", count: 8)
        let record = Fixtures.decision(
            51, session: "s-7f3a", headline: project + " · Bash: git push origin main", detail: "git push origin main", age: 1
        )
        let request = try await post(record)
        let lines = request.content.body.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 2)
        #expect(lines.dropFirst().first == "git push origin main")
        #expect(request.content.categoryIdentifier == "DECISION")
    }

    @Test func anMCPToolOffersOnlyOpen() async throws {
        let record = Fixtures.decision(
            52, session: "s-7f3a", tool: "mcp__github__create_issue", headline: "demo · mcp__github__create_issue",
            detail: #"{"title":"x"}"#, age: 1
        )
        let request = try await post(record)
        #expect(request.content.categoryIdentifier == "DECISION_REVIEW")
        #expect(request.content.body == "demo · mcp__github__create_issue")
    }

    @Test func aShortWriteOffersOnlyOpen() async throws {
        let record = Fixtures.decision(
            53, session: "s-7f3a", tool: "Write", headline: "demo · Write: /tmp/a",
            detail: #"{"content":"x","file_path":"/tmp/a"}"#, age: 1
        )
        let request = try await post(record)
        #expect(request.content.categoryIdentifier == "DECISION_REVIEW")
        #expect(request.content.body == "demo · Write: /tmp/a")
    }

    @Test(arguments: ["echo a\tb", "ls\u{200B}", "", "rm -rf build\nrm -rf src"])
    func aCommandThatWouldNotShowExactlyOffersOnlyOpen(_ command: String) async throws {
        let record = Fixtures.decision(54, session: "s-7f3a", headline: "demo · Bash", detail: command, age: 1)
        let request = try await post(record)
        #expect(request.content.categoryIdentifier == "DECISION_REVIEW")
        #expect(request.content.body == "demo · Bash")
    }

    @Test func approveFromANotificationIsRefusedForANonBashCard() {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        var opened = 0
        let router = NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: { opened += 1 })
        // Fixtures.decisions[1] is an Edit whose short detail fits the menu bar.
        router.respond(action: "APPROVE", identifier: Fixtures.id(2).uuidString)
        #expect(sent.all.isEmpty)
        #expect(opened == 1)
    }

    // MARK: I2 — test-only environment is honoured only with --host-only

    @Test func theHostRootIsIgnoredByTheWindowedApp() throws {
        let options = try LaunchOptions.parse(arguments: ["mc"], environment: ["MC_HOST_ROOT": "/tmp/mc-root"])
        #expect(options.hostRoot == nil)
        #expect(options.ignoredVariables == ["MC_HOST_ROOT"])
        #expect(options.paths == .standard())
        // Not even validated when it is not used.
        let invalid = try LaunchOptions.parse(arguments: ["mc"], environment: ["MC_HOST_ROOT": "relative"])
        #expect(invalid.ignoredVariables == ["MC_HOST_ROOT"])
    }

    @Test func theHostRootIsHonouredWhenHeadless() throws {
        let options = try LaunchOptions.parse(arguments: ["mc", "--host-only"], environment: ["MC_HOST_ROOT": "/tmp/mc-root"])
        #expect(options.hostRoot?.path == "/tmp/mc-root")
        #expect(options.ignoredVariables.isEmpty)
        #expect(try LaunchOptions.parse(arguments: ["mc"], environment: [:]).ignoredVariables.isEmpty)
    }

    @Test func anIgnoredVariableIsLoggedOnceByTheShell() throws {
        let rig = try ShellRig()
        var logged: [String] = []
        let options = LaunchOptions(hostOnly: false, hostRoot: nil, ignoredVariables: ["MC_HOST_ROOT"])
        _ = AppShell(environment: rig.environment(options: .success(options), log: { logged.append($0) }))
        #expect(logged == ["launch: ignored MC_HOST_ROOT (honoured only with --host-only)"])
        _ = AppShell(environment: rig.environment(log: { logged.append($0) }))
        #expect(logged.count == 1)
    }

    // MARK: M3 — quitting removes the sockets

    @Test func quittingStopsTheHostAndRemovesItsSockets() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(await eventually { shell.model.connection == .connected })
        #expect(FileManager.default.fileExists(atPath: rig.root.paths.controlSocket.path))
        rig.appEvents.post(name: NSApplication.willTerminateNotification, object: nil)
        // Synchronously: the app exits as soon as the notification returns.
        #expect(!FileManager.default.fileExists(atPath: rig.root.paths.controlSocket.path))
        #expect(!FileManager.default.fileExists(atPath: rig.root.paths.root.appendingPathComponent("hook.sock").path))
        await shell.shutdown()
    }

    @Test func quittingWithoutARoleIsHarmless() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        rig.appEvents.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(shell.phase == .choosingRole)
    }

    // MARK: M4 — switching roles

    @Test func switchingRolesWaitsForTheOldHostToStop() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(await eventually { shell.model.connection == .connected })
        shell.changeRole()
        shell.setup.role = .both
        shell.choose()
        #expect(await eventually { rig.runtimes.count == 2 && shell.model.connection == .connected })
        #expect(shell.model.connection == .connected)
        #expect(FileManager.default.fileExists(atPath: rig.root.paths.controlSocket.path))
        await shell.shutdown()
    }

    @Test func switchingToClientUnregistersTheLoginItem() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(await eventually { rig.login.status == .enabled })
        shell.changeRole()
        shell.setup.role = .client
        shell.setup.host = "me@studio.local"
        shell.choose()
        #expect(rig.login.unregistrations == 1)
        #expect(rig.login.status == .notRegistered)
        await shell.shutdown()
    }

    @Test func unregisteringLeavesAnItemThatIsNotOursAlone() {
        for status in [SMAppService.Status.notRegistered, .notFound] {
            let service = FakeLoginService(status: status)
            LoginItem(service: service).disable()
            #expect(service.unregistrations == 0)
        }
        for status in [SMAppService.Status.enabled, .requiresApproval] {
            let service = FakeLoginService(status: status)
            LoginItem(service: service).disable()
            #expect(service.unregistrations == 1)
        }
        let failing = FakeLoginService(status: .enabled)
        failing.fail = true
        var logged: [String] = []
        LoginItem(service: failing, log: { logged.append($0) }).disable()
        #expect(logged == ["login item: unregistering failed"])
    }

    // MARK: M6 — deciding another card keeps the reply in progress

    @Test func decidingAnotherCardKeepsTheReplyDraft() {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        model.select(decision: Fixtures.id(1))
        model.beginReply()
        model.replyDraft = "use a feature branch"
        model.decide(id: Fixtures.id(2), verdict: .deny)
        #expect(sent.all == [.decide(id: Fixtures.id(2), verdict: .deny, message: nil)])
        #expect(model.isReplying)
        #expect(model.replyDraft == "use a feature branch")
        #expect(model.selection.decisionId == Fixtures.id(1))
        model.submitReply()
        #expect(sent.all.last == .decide(id: Fixtures.id(1), verdict: .deny, message: "use a feature branch"))
        #expect(!model.isReplying)
        #expect(model.replyDraft.isEmpty)
    }
}
