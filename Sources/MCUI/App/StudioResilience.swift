import Foundation
import MCHost
import Observation
import ServiceManagement

/// Settings › General on the Studio: keeping it awake, resuming interrupted sessions, the
/// relaunch agent, and the remote-access readiness checklist. Each switch is saved to the
/// host's `resilience.json` at once and applied at once where it can be.
@MainActor
@Observable
public final class StudioResilience {
    public var keepAwake: Bool {
        didSet { if keepAwake != oldValue { keepAwakeChanged() } }
    }

    public var autoResume: Bool {
        didSet { if autoResume != oldValue { save() } }
    }

    public var relaunchAfterCrash: Bool {
        didSet { if relaunchAfterCrash != oldValue, !isReverting { relaunchChanged(from: oldValue) } }
    }

    /// The last checklist; nil until checked.
    public private(set) var readiness: [ReadinessItem]?
    public private(set) var isChecking = false
    /// What went wrong with the last change, if anything.
    public private(set) var problem: String?

    @ObservationIgnored private let url: URL
    @ObservationIgnored private let runtime: HostRuntime?
    @ObservationIgnored private let agent: RelaunchAgent?
    @ObservationIgnored private let executable: URL?
    @ObservationIgnored private let loginItem: LoginItem?
    @ObservationIgnored private let loginService: (any LoginItemService)?
    @ObservationIgnored private var isReverting = false
    /// The last change sent to the running host, for tests to await.
    @ObservationIgnored private(set) var applying: Task<Void, Never>?

    public init(
        url: URL,
        runtime: HostRuntime?,
        agent: RelaunchAgent?,
        executable: URL?,
        loginItem: LoginItem?,
        loginService: (any LoginItemService)?
    ) {
        self.url = url
        self.runtime = runtime
        self.agent = agent
        self.executable = RelaunchAgent.validatedExecutable(executable)
        self.loginItem = loginItem
        self.loginService = loginService
        let config = ResilienceConfig.load(from: url)
        keepAwake = config.keepAwake
        autoResume = config.autoResume
        relaunchAfterCrash = config.relaunchAfterCrash
        refreshAgent()
    }

    /// An installed agent names the program it starts. After the app was renamed (the
    /// executable is now `Octopod`) or moved, that program is gone: the plist is written
    /// again for this executable (nothing changes when it already names it).
    private func refreshAgent() {
        guard relaunchAfterCrash, let agent, agent.isInstalled, let executable else { return }
        do {
            try agent.install(executable: executable)
        } catch {
            problem = "Couldn’t update the relaunch agent in ~/Library/LaunchAgents."
        }
    }

    /// The relaunch agent needs the installed app (an `.app` bundle with an identifier).
    public var canRelaunch: Bool { agent != nil && executable != nil }

    private var config: ResilienceConfig {
        ResilienceConfig(keepAwake: keepAwake, autoResume: autoResume, relaunchAfterCrash: relaunchAfterCrash)
    }

    @discardableResult
    private func save() -> Bool {
        do {
            try config.save(to: url)
            problem = nil
            return true
        } catch {
            problem = "Couldn’t save this setting."
            return false
        }
    }

    private func keepAwakeChanged() {
        save()
        let (runtime, enabled) = (runtime, keepAwake)
        applying = Task { await runtime?.setKeepAwake(enabled) }
    }

    /// On: writes the LaunchAgent and retires the login item (the agent starts the app at
    /// login instead, so two copies never start). Off: the reverse. A failure is undone.
    private func relaunchChanged(from oldValue: Bool) {
        do {
            guard let agent, let executable else { throw RelaunchAgentError.invalidExecutable }
            if relaunchAfterCrash {
                try agent.install(executable: executable)
                loginItem?.disable()
            } else {
                try agent.remove()
                loginItem?.enable()
            }
            save()
        } catch {
            isReverting = true
            relaunchAfterCrash = oldValue
            isReverting = false
            problem = relaunchAfterCrash
                ? "Couldn’t remove the relaunch agent from ~/Library/LaunchAgents."
                : "Couldn’t add the relaunch agent: it needs the installed app."
        }
    }

    /// Runs the checklist on the host, plus how the app starts at login.
    public func checkReadiness() async {
        guard !isChecking else { return }
        isChecking = true
        let items = await runtime?.checkReadiness() ?? []
        readiness = items + [startItem()]
        isChecking = false
    }

    /// The `pmset` command for every power setting that needs fixing, when more than one does.
    public var combinedPowerFix: String? {
        readiness.flatMap(ReadinessProbe.combinedPowerFix)
    }

    func startItem() -> ReadinessItem {
        let title = "Opens at login"
        if relaunchAfterCrash, agent?.isInstalled == true {
            return ReadinessItem(
                id: "loginItem", title: title, state: .ok,
                detail: "The relaunch agent starts Octopod at login and again after a crash.")
        }
        switch loginService?.status {
        case .enabled?:
            return ReadinessItem(id: "loginItem", title: title, state: .ok, detail: "Octopod is a login item.")
        case .requiresApproval?:
            return ReadinessItem(
                id: "loginItem", title: title, state: .warning,
                detail: "Waiting for your approval in System Settings › General › Login Items.",
                fix: "open \"x-apple.systempreferences:com.apple.LoginItems-Settings.extension\"")
        default:
            return ReadinessItem(
                id: "loginItem", title: title, state: .warning,
                detail: "Not a login item: after a restart the host is back only once someone opens the app.")
        }
    }
}
