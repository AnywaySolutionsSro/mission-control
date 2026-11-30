import AppKit
import Foundation
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

private let sampleKey = "sk-ant-api03-" + String(repeating: "Ab3_-", count: 18) + "WXYZ"

private enum Budgets {
    static let start = Date(timeIntervalSince1970: 1_794_744_000) // 2026-11-15 12:00 UTC
    static let end = Date(timeIntervalSince1970: 1_797_336_000)   // 2026-12-15 12:00 UTC

    static let active = SupervisorBudget(
        state: .active, monthlyCapUSD: 200, spentUSD: 42.18, periodStart: start, periodEnd: end, reason: nil,
        today: UnattendedToday(scheduledUSD: 0.4, scheduledCeilingUSD: 1.5, wakes: 3, maxWakes: 24)
    )
    static let limited = SupervisorBudget(
        state: .limited, monthlyCapUSD: 200, spentUSD: 171.4, periodStart: start, periodEnd: end,
        reason: "Past the $160 warning: only work you ask for runs."
    )
}

/// The Supervisor page and its key and limits.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SupervisorSettingsTests {
    let fixedLocale = Locale(identifier: "en_US")
    let fixedZone = TimeZone(identifier: "UTC")!

    func shell(_ rig: ShellRig, role: AppRole = .both) throws -> AppShell {
        if role == .client {
            let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
            rig.store.save(role: .client, clientConfig: config)
        } else {
            rig.store.save(role: role, clientConfig: nil)
        }
        var environment = rig.environment()
        environment.fontFamilies = { ["Menlo"] }
        environment.home = rig.root.base.path
        // Never the system's Touch ID prompt: a laptop's lock is opened by a stand-in.
        environment.authenticator = FakeAuthenticator()
        return AppShell(environment: environment)
    }

    func window(_ shell: AppShell) -> some View {
        SettingsView(shell: shell, section: .supervisor)
            .environment(\.locale, fixedLocale)
            .environment(\.timeZone, fixedZone)
    }

    // MARK: Snapshots

    @Test func notConfigured() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig)
        assertAppearances(of: window(shell), size: SettingsView.size, named: "settings-supervisor-empty")
        #expect(rig.keys.storedKey == nil)
        await shell.shutdown()
    }

    @Test func configured() async throws {
        let rig = try ShellRig()
        try rig.keys.store(sampleKey)
        let shell = try shell(rig)
        let host = try #require(shell.hostSettings)
        host.load()
        host.draft?.supervisor.enabled = true
        host.draft?.supervisor.billingDay = 15
        shell.model.apply(.supervisorBudget(Budgets.active))
        assertAppearances(of: window(shell), size: SettingsView.size, named: "settings-supervisor-configured")
        await shell.shutdown()
    }

    @Test func limited() async throws {
        let rig = try ShellRig()
        try rig.keys.store(sampleKey)
        let shell = try shell(rig)
        let host = try #require(shell.hostSettings)
        host.load()
        host.draft?.supervisor.enabled = true
        shell.model.apply(.supervisorBudget(Budgets.limited))
        assertAppearances(of: window(shell), size: SettingsView.size, named: "settings-supervisor-limited")
        await shell.shutdown()
    }

    /// The whole page, unclipped, with Remove awaiting confirmation and a bad hard stop.
    @Test func wholePageConfirmingRemoval() async throws {
        let rig = try ShellRig()
        try rig.keys.store(sampleKey)
        let shell = try shell(rig)
        let host = try #require(shell.hostSettings)
        let key = try #require(shell.supervisorKey)
        host.load()
        key.load()
        key.askToRemove()
        host.draft?.supervisor.hardStopUSD = 250
        let page = SupervisorSettingsPage(host: host, key: key, budget: Budgets.active)
            .padding(Metrics.xxl)
            .frame(width: 600, height: 1_600, alignment: .top)
            .background { Backdrop(isWaiting: false) }
            .environment(\.locale, fixedLocale)
            .environment(\.timeZone, fixedZone)
        assertAppearances(of: page, size: CGSize(width: 600, height: 1_600), named: "settings-supervisor-page")
        await shell.shutdown()
    }

    @Test func theBriefingsCardNamesTheHourAndTheWeekday() {
        #expect(SupervisorBriefingsCard.hour(8) == "08:00" && SupervisorBriefingsCard.hour(23) == "23:00")
        #expect((1...7).map(SupervisorBriefingsCard.weekday) == SupervisorBriefingsCard.weekdays)
        #expect(SupervisorBriefingsCard.weekday(2) == "Monday")
        #expect(SupervisorBriefingsCard.weekday(0) == "Day 0" && SupervisorBriefingsCard.weekday(9) == "Day 9")
    }

    @Test func aLaptopSaysTheStudioHoldsTheKey() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .client)
        // A laptop starts locked, and Settings is behind the lock.
        await shell.lock.unlock()
        #expect(!shell.lock.isLocked)
        #expect(shell.supervisorKey == nil)
        #expect(shell.hostSettings == nil)
        #expect(SettingsSection.allCases.contains(.supervisor))
        let controller = NSHostingController(rootView: window(shell))
        #expect(renderPNG(controller, size: SettingsView.size) != nil)
        await shell.shutdown()
    }

    // MARK: The key

    @Test func savingStoresTheKeyClearsTheFieldAndShowsOnlyTheLastFour() throws {
        let store = FakeAPIKeyStore()
        let key = SupervisorKeySettings(store: store)
        key.load()
        #expect(key.hint == nil)
        #expect(!key.canSave)
        key.save() // nothing typed: nothing happens
        #expect(store.storedKey == nil)

        key.input = "  \(sampleKey) "
        #expect(key.canSave)
        key.save()
        #expect(store.storedKey == sampleKey)
        #expect(key.input.isEmpty)
        #expect(key.hint == "WXYZ")
        #expect(key.problem == nil)
    }

    @Test func storingOrRemovingAKeyTellsTheHostAndAFailureDoesNot() throws {
        let store = FakeAPIKeyStore()
        var changes = 0
        let key = SupervisorKeySettings(store: store) { changes += 1 }
        key.input = "sk-ant-not-long-enough"
        key.save()
        #expect(changes == 0)
        key.input = sampleKey
        key.save()
        #expect(changes == 1)
        store.failNext(with: -25293)
        key.remove()
        #expect(changes == 1)
        key.remove()
        #expect(changes == 2)
    }

    /// The running host has a supervisor: a client hears its budget at once, and a key
    /// stored in Settings makes the host look again (here it also finds edited limits).
    @Test func theHostReportsItsBudgetAndLooksAgainWhenTheKeyChanges() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig)
        #expect(await eventually { shell.model.supervisorBudget != nil })
        #expect(shell.model.supervisorBudget?.state == .notConfigured)
        #expect(shell.model.supervisorBudget?.monthlyCapUSD == 200)

        var config = try HostConfig.load(from: rig.root.paths.config)
        config.supervisor = SupervisorConfig(enabled: true, monthlyCapUSD: 120, warnUSD: 80, hardStopUSD: 110, billingDay: 9)
        try config.save(to: rig.root.paths.config)
        let key = try #require(shell.supervisorKey)
        key.input = sampleKey
        key.save()
        #expect(await eventually { shell.model.supervisorBudget?.monthlyCapUSD == 120 })
        // The test host reads no Keychain, so there is still no key for it.
        #expect(shell.model.supervisorBudget?.reason == "no API key stored")
        await shell.shutdown()
    }

    @Test func anInvalidKeyIsRefusedWithoutEchoingIt() throws {
        let store = FakeAPIKeyStore()
        let key = SupervisorKeySettings(store: store)
        key.input = "sk-ant-not-long-enough"
        key.save()
        #expect(store.storedKey == nil)
        let problem = try #require(key.problem)
        #expect(!problem.contains("not-long-enough"))
        #expect(problem.contains("sk-ant-"))
        #expect(key.input == "sk-ant-not-long-enough") // kept, to be corrected
        let card = SupervisorKeyCard(key: key).frame(width: 560)
        #expect(renderPNG(NSHostingController(rootView: card), size: CGSize(width: 560, height: 260)) != nil)
    }

    @Test func keychainFailuresAreShown() throws {
        let store = FakeAPIKeyStore()
        let key = SupervisorKeySettings(store: store)
        store.failNext(with: errSecInteractionNotAllowed)
        key.input = sampleKey
        key.save()
        #expect(key.problem == "The Keychain refused (error \(errSecInteractionNotAllowed)). Nothing was changed.")
        #expect(key.hint == nil)

        key.save()
        #expect(key.hint == "WXYZ")
        store.failNext(with: -25293)
        key.askToRemove()
        key.remove()
        #expect(key.hint == "WXYZ")
        #expect(key.problem != nil)
        #expect(!key.confirmingRemoval)
    }

    @Test func removingAsksFirst() throws {
        let store = FakeAPIKeyStore()
        try store.store(sampleKey)
        let key = SupervisorKeySettings(store: store)
        key.load()
        key.askToRemove()
        #expect(key.confirmingRemoval)
        key.cancelRemoval()
        #expect(!key.confirmingRemoval)
        #expect(store.storedKey == sampleKey)
        key.askToRemove()
        key.remove()
        #expect(store.storedKey == nil)
        #expect(key.hint == nil)
        #expect(key.problem == nil)
    }

    @Test func theButtonsDriveTheKey() throws {
        let store = FakeAPIKeyStore()
        try store.store(sampleKey)
        let key = SupervisorKeySettings(store: store)
        key.load()
        let row = StoredKeyRow(key: key, hint: "WXYZ")
        row.key.askToRemove()
        #expect(key.confirmingRemoval)
        #expect(SupervisorKeySettings.consoleURL.hasPrefix("https://console.anthropic.com/"))
    }

    // MARK: Limits and spend

    @Test func limitsAreValidatedAndSavedWithTheHostConfig() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig)
        let host = try #require(shell.hostSettings)
        host.load()
        host.draft?.supervisor.warnUSD = 195
        #expect(host.draft?.problem?.contains("below the hard stop") == true)
        #expect(!host.canSave)
        host.draft?.supervisor = SupervisorConfig(enabled: true, monthlyCapUSD: 150, warnUSD: 100, hardStopUSD: 140, billingDay: 12)
        #expect(host.canSave)
        await host.save()
        #expect(try HostConfig.load(from: rig.root.paths.config).supervisor.billingDay == 12)
        await shell.shutdown()
    }

    @Test func theSpendCardWordsEveryState() {
        #expect(SupervisorSpendCard.spend(Budgets.limited) == "$171.40 of $200.00")
        #expect(SupervisorSpendCard.period(Budgets.active, locale: fixedLocale, timeZone: fixedZone) == "Nov 15, 2026 – Dec 15, 2026")
        #expect(SupervisorSpendCard.state(.notConfigured).title == "Not configured")
        #expect(SupervisorSpendCard.state(.active).title == "Active")
        #expect(SupervisorSpendCard.state(.limited).title == "Limited")
        #expect(SupervisorSpendCard.state(.stopped).title == "Stopped")
    }

    @Test func theModelKeepsTheLatestBudget() {
        let model = AppModel()
        #expect(model.supervisorBudget == nil)
        model.apply(.supervisorBudget(Budgets.active))
        model.apply(.supervisorBudget(Budgets.limited))
        #expect(model.supervisorBudget == Budgets.limited)
    }
}
