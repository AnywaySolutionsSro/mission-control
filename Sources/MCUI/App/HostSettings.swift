import Foundation
import MCHost
import MCProtocol
import Observation

/// The host settings a user may edit, validated before anything is written.
public struct HostSettingsDraft: Equatable, Sendable {
    static let maxProjectRoots = 32
    static let maxPathLength = 1_024

    public var ntfyEnabled: Bool
    public var ntfyServer: String
    public var ntfyTopic: String
    public var projectRoots: [String]
    public var supervisor: SupervisorConfig
    /// The attention kinds pushed to the phone.
    public var ntfyKinds: Set<AttentionKind>
    /// "Approve from phone". Off unless the user turns it on.
    public var phoneApprovals: Bool
    /// "Clean up safe leftovers automatically" (off unless the user turns it on).
    public var cleansAutomatically = false

    public init(
        ntfyEnabled: Bool, ntfyServer: String, ntfyTopic: String, projectRoots: [String],
        supervisor: SupervisorConfig = .standard,
        ntfyKinds: Set<AttentionKind> = NtfyConfig.defaultPushKinds, phoneApprovals: Bool = false
    ) {
        self.ntfyEnabled = ntfyEnabled
        self.ntfyServer = ntfyServer
        self.ntfyTopic = ntfyTopic
        self.projectRoots = projectRoots
        self.supervisor = supervisor
        self.ntfyKinds = ntfyKinds
        self.phoneApprovals = phoneApprovals
    }

    public init(_ config: HostConfig) {
        self.init(
            ntfyEnabled: config.ntfy.enabled,
            ntfyServer: config.ntfy.server.absoluteString,
            ntfyTopic: config.ntfy.topic,
            projectRoots: config.projectRoots,
            supervisor: config.supervisor,
            ntfyKinds: config.ntfy.pushKinds,
            phoneApprovals: config.phone?.enabled ?? false
        )
        cleansAutomatically = config.housekeeping?.cleansAutomatically == true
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
        if projectRoots.count > Self.maxProjectRoots {
            return "Keep it to \(Self.maxProjectRoots) project folders or fewer."
        }
        if let bad = projectRoots.first(where: { !Self.isValidRoot($0) }) {
            return "“\(bad)” isn’t a usable folder path."
        }
        return supervisor.problem
    }

    static func isValidRoot(_ root: String) -> Bool {
        (root.hasPrefix("/") || root == "~" || root.hasPrefix("~/"))
            && root.utf8.count <= maxPathLength
            && !root.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// `current` with this draft applied (check `problem` first).
    func applied(to current: HostConfig) -> HostConfig {
        var config = current
        config.ntfy = ntfy
        config.projectRoots = projectRoots
        config.supervisor = supervisor
        // Written only once the user has touched it, so an untouched config stays as it was.
        if cleansAutomatically || current.housekeeping != nil {
            config.housekeeping = HousekeepingConfig(cleansAutomatically: cleansAutomatically)
        }
        // The reply topic is made the first time this is turned on, and kept after that.
        if phoneApprovals || current.phone != nil {
            var phone = current.phone ?? .generate()
            phone.enabled = phoneApprovals
            config.phone = phone
        }
        return config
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
            let config = try HostConfig.load(from: url)
            saved = config
            draft = HostSettingsDraft(config)
            loadProblem = nil
        } catch {
            loadProblem = "The host’s settings appear here once it has started."
        }
    }

    public var hasChanges: Bool {
        guard let draft, let saved else { return false }
        return draft != HostSettingsDraft(saved)
    }

    public var canSave: Bool {
        hasChanges && draft?.problem == nil
    }

    /// Validates, writes the file and asks the host to apply it.
    public func save() async {
        guard canSave, let saved, let config = draft?.applied(to: saved) else { return }
        do {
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

    /// Adds the folder the open panel returned; duplicates are ignored.
    public func addFolder(_ result: Result<URL, any Error>) {
        guard case .success(let folder) = result, folder.isFileURL else { return }
        let path = HostSettingsDraft.storedPath(folder, home: home)
        guard draft?.projectRoots.contains(path) == false else { return }
        draft?.projectRoots.append(path)
    }

    public func removeRoot(_ root: String) {
        draft?.projectRoots.removeAll { $0 == root }
    }
}
