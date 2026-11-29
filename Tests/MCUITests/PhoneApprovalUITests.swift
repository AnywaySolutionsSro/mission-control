import Foundation
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Synchronization
import Testing
@testable import MCUI

/// A pretend ntfy server and phone in one: a push that carries a Verify button is "tapped"
/// at once, which publishes the button's token on the reply topic. Nothing leaves the process.
final class LoopbackNtfy: HTTPPosting, NtfyStreaming, Sendable {
    private let feed = AsyncStream<String>.makeStream()
    private let state = Mutex<(posts: [String], closed: Bool)>(([], false))

    var posts: [String] { state.withLock { $0.posts } }
    var closed: Bool { state.withLock { $0.closed } }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int {
        state.withLock { $0.posts.append(String(decoding: body, as: UTF8.self)) }
        let actions = headers["Actions"] ?? ""
        if actions.hasPrefix("http, Verify, "), let body = actions.components(separatedBy: ", ").first(where: { $0.hasPrefix("body=") }) {
            let token = body.dropFirst("body=".count)
            feed.continuation.yield(#"{"id":"t1","time":1,"event":"message","topic":"mc-reply-topic","message":"\#(token)"}"# + "\n")
        }
        return 200
    }

    func read(_ url: URL, onByte: (UInt8) async -> Void) async throws {
        defer { state.withLock { $0.closed = true } }
        for await text in feed.stream {
            for byte in text.utf8 { await onByte(byte) }
        }
        try await Task.sleep(for: .seconds(3_600))
    }
}

final class InMemorySecrets: PhoneSecretStoring, Sendable {
    private let stored = Mutex<Data?>(nil)
    var secret: Data? { stored.withLock { $0 } }
    func load() throws -> Data? { stored.withLock { $0 } }
    func save(_ secret: Data) throws { stored.withLock { $0 = secret } }
}

extension HostRoot {
    /// Rewrites the config with ntfy on and "Approve from phone" as given.
    func enablePhone(_ enabled: Bool = true) throws {
        var config = try HostConfig.load(from: paths.config)
        config.ntfy.enabled = true
        config.phone = PhoneApprovalsConfig(enabled: enabled, replyTopic: "mc-reply-topic")
        try config.save(to: paths.config)
    }
}

/// The limit only ends a hang. It also counts the time a test waits for the main actor,
/// which other suites' renders can hold for minutes in a full parallel run, so it is far
/// above the second or two these tests take.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(15)))
struct PhoneApprovalRuntimeTests {
    private func runtime(_ root: HostRoot, _ ntfy: LoopbackNtfy, _ secrets: InMemorySecrets) -> HostRuntime {
        HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: NoTmuxRunner(),
            http: ntfy, replies: ntfy, secrets: secrets, loginPath: stubLoginPath())
    }

    @Test func theTestPushGoesRoundThroughTheRunningHost() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        try root.enablePhone()
        let ntfy = LoopbackNtfy()
        let secrets = InMemorySecrets()
        let runtime = runtime(root, ntfy, secrets)
        #expect(await runtime.testPhone() == .unavailable)
        try await runtime.start()
        // The signing secret was made on first use and went to the secret store only.
        #expect(secrets.secret?.count == 32)
        let config = try String(contentsOf: root.paths.config, encoding: .utf8)
        #expect(!config.contains(try #require(secrets.secret).base64EncodedString()))
        #expect(await runtime.testPhone() == .verified)
        #expect(ntfy.posts == ["Test push. Tap Verify: nothing is approved or denied."])
        // Saving unrelated settings keeps the service.
        #expect(await runtime.reloadConfig())
        #expect(!ntfy.closed)
        runtime.stop()
        #expect(await eventually { ntfy.closed })
        #expect(await runtime.testPhone() == .unavailable)
    }

    @Test func turningItOffInSettingsStopsListening() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        try root.enablePhone()
        let ntfy = LoopbackNtfy()
        let runtime = runtime(root, ntfy, InMemorySecrets())
        try await runtime.start()
        try root.enablePhone(false)
        #expect(await runtime.reloadConfig())
        #expect(await eventually { ntfy.closed })
        #expect(await runtime.testPhone() == .unavailable)
        runtime.stop()
    }

    @Test func aHostWithoutPhoneApprovalsNeverOpensTheReplyStreamOrTheSecretStore() async throws {
        let root = try HostRoot(ntfyEnabled: true)
        defer { root.cleanUp() }
        let ntfy = LoopbackNtfy()
        let secrets = InMemorySecrets()
        let runtime = runtime(root, ntfy, secrets)
        try await runtime.start()
        #expect(await runtime.testPhone() == .unavailable)
        runtime.stop()
        #expect(secrets.secret == nil)
        #expect(!ntfy.closed)
    }

    @Test func theCoordinatorReportsUnavailableWithoutARunningHost() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let model = AppModel()
        let router = NotificationRouter(center: FakeNotificationCenter(), model: model, isAppActive: { false }, onOpen: {})
        let laptop = AppCoordinator(
            role: .client, model: model, makeConnection: { _ in fatalError("never connects") }, host: nil, notifications: router)
        #expect(await laptop.testPhoneApprovals() == .unavailable)
        let studio = AppCoordinator(
            role: .both, model: model, makeConnection: { _ in fatalError("never connects") },
            host: makeRuntime(root), notifications: router)
        #expect(await studio.testPhoneApprovals() == .unavailable)
    }
}

@MainActor
@Suite(.serialized)
struct PhoneApprovalSettingsTests {
    /// Settings over a config file, with a scripted test push.
    @MainActor
    final class Rig {
        let root: HostRoot
        var outcome = PhoneApprovals.TestOutcome.verified
        var tests = 0
        private(set) var settings: HostSettings!

        init() throws {
            root = try HostRoot()
            settings = HostSettings(
                url: root.paths.config, home: "/Users/me",
                reload: { true },
                testPhone: { [weak self] in
                    // Held weakly: a test push that returns after the rig is gone must not trap.
                    guard let self else { return .unavailable }
                    tests += 1
                    return outcome
                })
        }

        deinit {
            root.cleanUp()
        }

        var stored: HostConfig { get throws { try HostConfig.load(from: root.paths.config) } }
    }

    @Test func approveFromPhoneIsOffByDefault() throws {
        let rig = try Rig()
        rig.settings.load()
        #expect(rig.settings.draft?.phoneApprovals == false)
        #expect(try rig.stored.phone == nil)
        #expect(HostSettingsDraft(ntfyEnabled: true, ntfyServer: "https://ntfy.sh", ntfyTopic: "t").phoneApprovals == false)
    }

    @Test func savingOtherSettingsAddsNoPhoneSection() async throws {
        let rig = try Rig()
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        await rig.settings.save()
        #expect(try rig.stored.phone == nil)
    }

    @Test func turningItOnMakesARandomReplyTopicThatIsKeptAfterwards() async throws {
        let rig = try Rig()
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        rig.settings.draft?.phoneApprovals = true
        #expect(rig.settings.hasChanges)
        await rig.settings.save()
        let first = try #require(try rig.stored.phone)
        #expect(first.enabled)
        #expect(first.replyTopic.wholeMatch(of: /mc-[a-z2-7]{32}/) != nil)
        #expect(first.replyTopic != (try rig.stored.ntfy.topic))
        #expect(first.delaySeconds == 120)
        #expect(!rig.settings.hasChanges)
        #expect(rig.settings.draft?.phoneApprovals == true)

        rig.settings.draft?.phoneApprovals = false
        await rig.settings.save()
        #expect(try rig.stored.phone == PhoneApprovalsConfig(enabled: false, replyTopic: first.replyTopic))
        rig.settings.draft?.phoneApprovals = true
        await rig.settings.save()
        #expect(try rig.stored.phone == first)
    }

    @Test func theTestNeedsSavedSettingsWithBothSwitchesOn() async throws {
        let rig = try Rig()
        #expect(!rig.settings.canTestPhone) // not loaded
        rig.settings.load()
        #expect(!rig.settings.canTestPhone) // ntfy off
        await rig.settings.runPhoneTest()
        #expect(rig.tests == 0 && rig.settings.phoneTest == nil)
        rig.settings.draft?.ntfyEnabled = true
        await rig.settings.save()
        #expect(!rig.settings.canTestPhone) // approve from phone off
        rig.settings.draft?.phoneApprovals = true
        #expect(!rig.settings.canTestPhone) // not saved yet
        await rig.settings.save()
        #expect(rig.settings.canTestPhone)
        rig.settings.draft?.phoneApprovals = false
        #expect(!rig.settings.canTestPhone)
    }

    @Test func runningTheTestShowsWaitingThenTheOutcome() async throws {
        let rig = try Rig()
        try rig.root.enablePhone()
        rig.settings.load()
        let settings = rig.settings!
        await settings.runPhoneTest()
        #expect(settings.phoneTest == .finished(.verified))
        #expect(rig.tests == 1)
        rig.outcome = .timedOut
        await settings.runPhoneTest()
        #expect(settings.phoneTest == .finished(.timedOut))
        #expect(settings.canTestPhone)
    }

    @Test func withoutATestHookTheTestReportsUnavailable() async throws {
        let rig = try HostSettingsRig()
        try rig.root.enablePhone()
        rig.settings.load()
        await rig.settings.runPhoneTest()
        #expect(rig.settings.phoneTest == .finished(.unavailable))
    }

    @Test func aPhoneDecisionIsLabelledInDecidedForYou() {
        let phone = Fixtures.decision(
            1, session: "s-7f3a", headline: "demo · Bash: npm install", detail: "npm install", age: 0,
            status: .allowed, decidedBy: .phone)
        #expect(DecidedRowModel(phone).decidedBy == "you · phone")
    }
}

/// The "Approve from phone" card, in dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct PhoneApprovalViewTests {
    static let size = CGSize(width: 600, height: 330)

    private func card(_ host: HostSettings) throws -> some View {
        let draft = try #require(host.draft)
        return Canvas(alignment: .top) {
            PhoneApprovalCard(host: host, draft: .constant(draft))
        }
    }

    @Test func offUntilTurnedOn() throws {
        let rig = try PhoneApprovalSettingsTests.Rig()
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        assertAppearances(of: try card(rig.settings), size: Self.size, named: "phone-approval-off")
    }

    @Test func onAndVerified() async throws {
        let rig = try PhoneApprovalSettingsTests.Rig()
        try rig.root.enablePhone()
        rig.settings.load()
        await rig.settings.runPhoneTest()
        assertAppearances(of: try card(rig.settings), size: Self.size, named: "phone-approval-verified")
    }

    @Test func dimmedWhilePhonePushIsOff() throws {
        let rig = try PhoneApprovalSettingsTests.Rig()
        rig.settings.load()
        assertAppearances(of: try card(rig.settings), size: Self.size, named: "phone-approval-ntfy-off")
    }

    @Test func theNotificationsPageShowsTheCardBelowPhonePush() async throws {
        let rig = try PhoneApprovalSettingsTests.Rig()
        try rig.root.enablePhone()
        rig.settings.load()
        let appSettings = AppSettings(
            preferences: AppPreferences(defaults: ScratchDefaults().defaults), updater: nil,
            applyAppearance: { _ in }, fontFamilies: { [] })
        let page = ScrollView {
            NotificationSettingsPage(settings: appSettings, host: rig.settings)
                .padding(24)
        }
        .background(Palette.canvas)
        assertAppearances(of: page, size: CGSize(width: 640, height: 900), named: "notifications-with-phone-approval")
    }

    @Test func theStatusLineDescribesEveryState() {
        func text(_ test: HostSettings.PhoneTest?, canTest: Bool = true) -> String {
            PhoneApprovalCard.line(test: test, canTest: canTest).text
        }
        #expect(text(nil) == "The test approves nothing: it only checks the round trip.")
        #expect(text(nil, canTest: false) == "Turn this on and save to send a test push.")
        #expect(text(.waiting) == "Test push sent. Tap Verify on your phone.")
        #expect(text(.finished(.verified)).hasPrefix("Verified"))
        #expect(text(.finished(.timedOut)) == "No tap arrived within 2 minutes.")
        #expect(text(.finished(.notSent)) == "The ntfy server didn’t accept the test push.")
        #expect(text(.finished(.unavailable)).hasPrefix("Phone approvals aren’t running"))
    }

    @Test func theButtonRunsTheTest() async throws {
        let rig = try PhoneApprovalSettingsTests.Rig()
        try rig.root.enablePhone()
        rig.settings.load()
        let draft = try #require(rig.settings.draft)
        PhoneApprovalCard(host: rig.settings, draft: .constant(draft)).test()
        #expect(await eventually { rig.settings.phoneTest == .finished(.verified) })
        #expect(rig.tests == 1)
    }
}
