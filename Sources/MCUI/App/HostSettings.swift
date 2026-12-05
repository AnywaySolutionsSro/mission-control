import Foundation
import MCHost
import MCProtocol
import Observation

/// The host settings a user may edit, validated before anything is written. Project
/// sources are not part of it: they are added and removed through the host at once
/// (`ProjectSourcesModel`), from either Mac.
public struct HostSettingsDraft: Equatable, Sendable {
    public var ntfyEnabled: Bool
    public var ntfyServer: String
    public var ntfyTopic: String
    public var supervisor: SupervisorConfig
    /// The attention kinds pushed to the phone.
    public var ntfyKinds: Set<AttentionKind>
    /// "Approve from phone". Off unless the user turns it on.
    public var phoneApprovals: Bool
    /// Settings › Housekeeping: "Clean up automatically" (on unless the user turns it
    /// off), the interval, the low-disk threshold, the ages and "Never touch".
    public var housekeeping = HousekeepingConfig.standard

    public init(
        ntfyEnabled: Bool, ntfyServer: String, ntfyTopic: String,
        supervisor: SupervisorConfig = .standard,
        ntfyKinds: Set<AttentionKind> = NtfyConfig.defaultPushKinds, phoneApprovals: Bool = false
    ) {
        self.ntfyEnabled = ntfyEnabled
        self.ntfyServer = ntfyServer
        self.ntfyTopic = ntfyTopic
        self.supervisor = supervisor
        self.ntfyKinds = ntfyKinds
        self.phoneApprovals = phoneApprovals
    }

    public init(_ config: HostConfig) {
        self.init(
            ntfyEnabled: config.ntfy.enabled,
            ntfyServer: config.ntfy.server.absoluteString,
            ntfyTopic: config.ntfy.topic,
            supervisor: config.supervisor,
            ntfyKinds: config.ntfy.pushKinds,
            phoneApprovals: config.phone?.enabled ?? false
        )
        // As stored, so that a row the host cannot use is shown, and must go before saving.
        housekeeping = config.housekeeping ?? .standard
    }

    /// Stands in for a server that does not parse, so it fails `NtfyConfig`'s checks.
    static let unparsableServer = URL(string: "about:blank")!

    /// The ntfy settings as typed; `problem` says whether they pass `NtfyConfig`'s checks.
    var ntfy: NtfyConfig {
        let server = ntfyServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return NtfyConfig(
            server: URL(string: server) ?? Self.unparsableServer,
            topic: ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: ntfyEnabled
        ).with(pushKinds: ntfyKinds)
    }

    /// What to fix before saving, or nil.
    public var problem: String? {
        if ntfy.validatedHost == nil {
            return "The ntfy server must be https:// (http:// only for localhost), with no path, user or query."
        }
        if !ntfy.hasSafeTopic {
            return "The topic may use letters, digits, “-” and “_”, up to 64 characters."
        }
        return supervisor.problem ?? housekeeping.problem
    }

    /// `current` with this draft applied (check `problem` first).
    func applied(to current: HostConfig) -> HostConfig {
        var config = current
        config.ntfy = ntfy
        config.supervisor = supervisor
        // Written whole, and only once it differs from the standard settings or was stored
        // before, so an untouched config stays as it was.
        if housekeeping != .standard || current.housekeeping != nil {
            config.housekeeping = HousekeepingConfig(
                cleansAutomatically: housekeeping.cleansAutomatically, intervalHours: housekeeping.intervalHours,
                lowDiskGB: housekeeping.lowDiskGB, scratchpadDays: housekeeping.scratchpadDays,
                buildFolderDays: housekeeping.buildFolderDays, exclusions: housekeeping.exclusions,
                buildFolderProjects: housekeeping.buildFolderProjects)
        }
        // The reply topic is made the first time this is turned on, and kept after that.
        if phoneApprovals || current.phone != nil {
            var phone = current.phone ?? .generate()
            phone.enabled = phoneApprovals
            config.phone = phone
        }
        return config
    }

    /// Adds a folder, as typed or picked, to one of the housekeeping folder lists
    /// (`exclusions` or `buildFolderProjects`); `HousekeepingConfig.exclusionProblem` says
    /// why one cannot be. One already listed is not added twice. Nil when added.
    public mutating func addRow(_ raw: String, to list: WritableKeyPath<HousekeepingConfig, [String]>) -> String? {
        if let problem = HousekeepingConfig.exclusionProblem(raw) { return problem }
        if housekeeping[keyPath: list].count >= HousekeepingConfig.maxExclusions { return "Each folder list holds at most 50 folders." }
        if !housekeeping[keyPath: list].contains(raw) { housekeeping[keyPath: list].append(raw) }
        return nil
    }

    public mutating func removeRow(_ path: String, from list: WritableKeyPath<HousekeepingConfig, [String]>) {
        housekeeping[keyPath: list].removeAll { $0 == path }
    }

    /// The absolute path of the folder the Studio's folder picker returned.
    static func exclusionPath(_ result: Result<URL, any Error>) -> String? {
        guard case .success(let folder) = result, folder.isFileURL else { return nil }
        return folder.standardizedFileURL.path
    }

    /// A folder as stored: `~/…` inside `home`, otherwise its absolute path.
    static func storedPath(_ url: URL, home: String) -> String {
        let path = url.standardizedFileURL.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// The host's config file in Settings (only where this Mac runs the host): ntfy, the
/// project folders and the supervisor's limits. Saving goes through `HostConfig`'s validation and atomic 0600 write,
/// then the running host applies the file in place.
@MainActor
@Observable
public final class HostSettings {
    public enum Status: Equatable, Sendable {
        case applied
        case savedForNextStart
        case failed(String)
    }

    /// The draft being edited; nil until the config file loads.
    public var draft: HostSettingsDraft?
    public private(set) var status: Status?
    /// Why the file could not be read (for example, the host has not created it yet).
    public private(set) var loadProblem: String?
    @ObservationIgnored private var saved: HostConfig?
    @ObservationIgnored let url: URL
    @ObservationIgnored let home: String
    @ObservationIgnored private let reload: @MainActor () async -> Bool
    @ObservationIgnored private let testPhone: @MainActor () async -> PhoneApprovals.TestOutcome
    /// The phone test push: running, or how the last one ended.
    public private(set) var phoneTest: PhoneTest?

    public enum PhoneTest: Equatable, Sendable {
        case waiting
        case finished(PhoneApprovals.TestOutcome)
    }

    /// `reload` asks the running host to apply the saved file; it returns whether it did.
    /// `testPhone` sends the phone test push and waits for its button to come back.
    public init(
        url: URL, home: String,
        reload: @escaping @MainActor () async -> Bool,
        testPhone: @escaping @MainActor () async -> PhoneApprovals.TestOutcome = { .unavailable }
    ) {
        self.url = url
        self.home = home
        self.reload = reload
        self.testPhone = testPhone
    }

    /// The test needs the saved settings to be the ones the host runs.
    public var canTestPhone: Bool {
        guard let saved else { return false }
        return !hasChanges && saved.ntfy.enabled && saved.phone?.enabled == true && phoneTest != .waiting
    }

    /// Sends a test push whose button the host verifies end to end. Decides nothing.
    public func runPhoneTest() async {
        guard canTestPhone else { return }
        phoneTest = .waiting
        phoneTest = .finished(await testPhone())
    }

    /// Reads the file, unless there are edits not yet saved.
    public func load() {
        guard !hasChanges else { return }
        do {
            let config = try HostConfig.load(from: url, home: home)
            saved = config
            draft = HostSettingsDraft(config)
            loadProblem = nil
        } catch {
            loadProblem = FileManager.default.fileExists(atPath: url.path)
                ? Self.unreadableFile : "The host’s settings appear here once it has started."
        }
    }

    /// Shown when the config file is there but does not load (a value of the wrong type).
    static let unreadableFile = "The host’s config file has a value it can’t use, so its settings can’t be shown. Fix or remove that value in config.json in the host’s data folder."

    /// What Settings › Housekeeping says while the stored settings hold a folder row the
    /// host cannot use (`HousekeepingConfig.damage`); nil when they hold none. The host
    /// runs as usual; only housekeeping is held back.
    public static func invalidFile(_ housekeeping: HousekeepingConfig) -> String? {
        guard let damage = housekeeping.damage else { return nil }
        let never = housekeeping.exclusions.count > HousekeepingConfig.maxExclusions
            || housekeeping.exclusions.contains { HousekeepingConfig.exclusionProblem($0) != nil }
        let held = never ? " Until then nothing is removed, not even by your click." : ""
        return "The host’s config file has a housekeeping folder it can’t use: " + TextSanitizer.plain(damage, maxLength: 200)
            + ". Automatic clean-up is off until you remove it here and save." + held
    }

    public var hasChanges: Bool {
        guard let draft, let saved else { return false }
        return draft != HostSettingsDraft(saved)
    }

    public var canSave: Bool {
        hasChanges && draft?.problem == nil
    }

    /// Validates, writes the file and asks the host to apply it. The draft is applied to
    /// the file as it is now, so a project source the host added meanwhile is kept.
    public func save() async {
        guard canSave, let saved, let edited = draft else { return }
        let config: HostConfig
        do {
            config = edited.applied(to: (try? HostConfig.load(from: url, home: home)) ?? saved)
            try config.validate()
            try config.save(to: url)
        } catch {
            status = .failed("Couldn’t write the settings file.")
            return
        }
        self.saved = config
        draft = HostSettingsDraft(config)
        status = await reload() ? .applied : .savedForNextStart
    }

    /// A fresh, random topic (the old one stops receiving pushes once saved).
    public func generateTopic() {
        draft?.ntfyTopic = NtfyConfig.generate().topic
    }

    /// The path the Studio's folder picker returned, as a source is typed (`~/…` inside home).
    public func pickedPath(_ result: Result<URL, any Error>) -> String? {
        guard case .success(let folder) = result, folder.isFileURL else { return nil }
        return HostSettingsDraft.storedPath(folder, home: home) + "/"
    }
}
