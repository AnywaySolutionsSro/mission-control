import Foundation
import MCProtocol

/// The handshake of spec §4.3 and what it must find, in this order:
///
/// 1. the launch spec is one a session can start from (no fork, safe model and effort):
///    checked by `start()` before the process is spawned;
/// 2. `initialize`: the supported Codex minor, then `initialized`;
/// 3. `account/read`: the ChatGPT subscription;
/// 4. `config/read`, only when the spec says the folder is trusted: Codex's config must hold
///    a `trusted` entry for the folder itself;
/// 5. `thread/start` or `thread/resume`, with the policy of the mode and of that trust. Its
///    reply is checked, and `ready` emitted, when the line is read (`threadLoaded`);
/// 6. the optional reads: `account/rateLimits/read`, `model/list`,
///    `collaborationMode/list`, `skills/list`.
///
/// Steps 1 to 5 must succeed. A read of step 6 that is refused or times out leaves its part
/// of the catalog empty, and the session starts all the same.
extension CodexSession {
    /// What a session in a folder Codex does not trust is told when it asks for more.
    static let untrustedFolder = "Codex does not trust this folder"
    /// `AgentNotice.warning` code: the spec said "trusted" and Codex did not confirm it.
    static let untrustedFolderWarning = "codex-folder-untrusted"
    static let unknownVersion = "unknown"
    static let readOnlySandbox = "readOnly"
    /// The sandboxes a thread load of Octopod's can have asked for, as a thread's reply names them.
    static let restorableSandboxes: [JSONValue?] = [
        CodexSandboxPolicy.readOnly(network: false).json["type"], CodexSandboxPolicy.workspaceWrite(network: false).json["type"],
    ]
    static let maxSkillFolders = 16
    static let maxEfforts = 16

    func handshake() async throws(AgentFailure) {
        try await greet()
        try await requireSubscription()
        trusted = try await folderIsTrusted()
        guard trusted || mode != .bypass else { throw .refused(Self.untrustedFolder) }
        // What `ready` reports is the policy that really runs: an untrusted folder accepts no edits.
        if !trusted, mode == .acceptEdits { mode = .rules }
        try await openThread()
        let reads = await readOptional([.accountRateLimitsRead, .modelList, .collaborationModeList, .skillsList(cwd: cwd)])
        try requireStarting()
        phase = .running
        announce(limits: reads[0], models: reads[1], modes: reads[2], skills: reads[3], at: clock())
        note("ready: \(trusted ? "trusted" : "untrusted") folder")
    }

    /// The last events of a start: `catalog`, the limits read at the start, and the
    /// warnings. Each argument is the result of its read, or `nil` for one that has none.
    func announce(limits: JSONValue?, models: JSONValue?, modes: JSONValue?, skills: JSONValue?, at now: Date) {
        let read = limits.map { mapper.limitsReported($0["rateLimits"], at: now) } ?? []
        let catalog = Self.catalog(sessionId: spec.sessionId, models: models, modes: modes, skills: skills, trusted: trusted)
        publish([.catalog(catalog)] + read + warnings())
    }

    /// What the session does differently from what its spec asked, as warning codes.
    func warnings() -> [AgentEvent] {
        var codes: [String] = []
        if spec.folderTrusted, !trusted { codes.append(Self.untrustedFolderWarning) }
        if !spec.extraDirectories.isEmpty { codes.append(Self.extraDirectoriesWarning) }
        return codes.map { .notice(.warning($0)) }
    }

    /// The thread to resume, or `nil` for a new one. Checked before the process is spawned:
    /// a fork is not loaded at launch (the engine resumes the thread `thread/fork` returns),
    /// a thread id is a UUID, and a model or effort is a plain option name.
    func launchedThread() throws(AgentFailure) -> String? {
        guard model.map(LaunchRecord.isSafeOption) ?? true else { throw .launchFailed("unsafe model") }
        guard effort.map(LaunchRecord.isSafeOption) ?? true else { throw .launchFailed("unsafe effort") }
        guard cwd.hasPrefix("/"), CodexShown.isClean(cwd, maxLength: CodexShown.pathLength) else {
            throw .launchFailed("working directory")
        }
        switch spec.conversation {
        case .new: return nil
        case .resume(let id):
            guard CodexEventMapper.isThreadId(id) else { throw .handshakeFailed("thread id") }
            return id
        case .fork: throw .unsupported("fork at launch")
        }
    }

    /// `initialize` and `initialized`. The `userAgent` names the Codex that answers: it is
    /// checked for every process, since the binary can change under a running app.
    private func greet() async throws(AgentFailure) {
        try Self.requireSupported(try await request(.initialize))
        try await write(.initialized, name: "initialized")
    }

    /// The reply to `initialize` must name the supported Codex minor.
    static func requireSupported(_ hello: JSONValue) throws(AgentFailure) {
        let agent = WireField.string(hello, "userAgent") ?? ""
        guard CodexVersionGate.check(userAgent: agent) else {
            let found = CodexVersionGate.version(userAgent: agent)?.description ?? Self.unknownVersion
            throw .versionUnsupported(found: found, supported: CodexVersionGate.supported)
        }
    }

    /// The account must be the ChatGPT subscription. No account at all asks for a sign-in;
    /// any other kind (an API key, a cloud provider) would bill per token: `apiKeyInUse`.
    /// Nothing of the account but its kind is kept.
    private func requireSubscription() async throws(AgentFailure) {
        try requireSubscription(try await request(.accountRead))
    }

    /// The reply to `account/read` must name the ChatGPT subscription.
    func requireSubscription(_ reply: JSONValue) throws(AgentFailure) {
        guard let account = WireField.value(reply, "account") else {
            publish([.notice(.authRequired)])
            throw .handshakeFailed("not signed in")
        }
        guard WireField.string(account, "type") == Self.subscriptionAccount else { throw .apiKeyInUse }
    }

    /// True only when the launch spec says the folder is trusted and Codex's own record says
    /// so too: `config/read` must hold a `trusted` entry for this very folder
    /// (`CodexTrust.recordsTrust`). The read can only narrow: a spec that says "untrusted" is
    /// not asked about, and a refused or unreadable answer is "untrusted".
    private func folderIsTrusted() async throws(AgentFailure) -> Bool {
        guard spec.folderTrusted else { return false }
        switch await call(.configRead(cwd: cwd)) {
        case .result(let value): return CodexTrust.recordsTrust(cwd: cwd, configRead: value)
        case .error: return false
        case .failed(let failure): throw failure
        }
    }

    /// Loads the thread with the policy of the mode and the folder's trust. Its reply is
    /// judged by `threadLoaded` when the line is read; what that found is thrown here.
    private func openThread() async throws(AgentFailure) {
        let policy = CodexLaunch.policy(mode: mode, folderTrusted: trusted)
        let params = CodexThreadParams(
            cwd: cwd, sandbox: policy.threadSandbox, approvalPolicy: policy.approval, model: model, effort: effort,
            hooksEnabled: hooksEnabled)
        _ = try await request(resumedThread.map { .threadResume(id: $0, params) } ?? .threadStart(params))
        if let threadFailure { throw threadFailure }
    }

    /// The reply to `thread/start` or `thread/resume`, read in line order: `ready` and
    /// `metrics` go out before anything the thread then says. The thread must be the one
    /// asked for, and Codex must report the sandbox that was asked for (read-only in a
    /// folder that is not trusted, and never a wider one than the mode's), or the session
    /// stops and nothing is announced.
    ///
    /// A journal's thread was loaded by an earlier host, with the mode of that time. So
    /// while a journal is folded, a trusted folder also accepts the other sandbox a load can
    /// ask for (`restorableSandboxes`). A folder that is not trusted accepts read-only alone.
    func threadLoaded(_ opened: JSONValue) {
        let ready = mapper.threadOpened(opened, mode: mode, subscription: Self.subscriptionAccount)
        guard let loaded = mapper.threadId else { return threadFailure = .handshakeFailed("unreadable thread") }
        guard resumedThread.map({ $0.lowercased() == loaded.lowercased() }) ?? true else {
            return threadFailure = .handshakeFailed("thread mismatch")
        }
        let asked = CodexLaunch.policy(mode: mode, folderTrusted: trusted).sandbox.json["type"]
        let reported = opened["sandbox"]?["type"]
        let restorable = restoring.folding && trusted && Self.restorableSandboxes.contains(reported)
        guard reported == asked || restorable else { return threadFailure = .handshakeFailed("unexpected sandbox") }
        thread = loaded
        model = model ?? mapper.model
        effort = effort ?? Self.option(opened, "reasoningEffort")
        publish(ready)
    }

    /// One result per method, `nil` for a read that was refused. After one that timed out, or
    /// when the process is gone, the rest are not sent.
    private func readOptional(_ methods: [CodexMethod]) async -> [JSONValue?] {
        var results: [JSONValue?] = []
        var stopped = false
        for method in methods {
            var result: JSONValue?
            if !stopped {
                switch await call(method) {
                case .result(let value): result = value
                case .error: break
                case .failed: stopped = true
                }
            }
            results.append(result)
        }
        return results
    }

    /// The handshake may go on: the process lives and nothing stopped the session.
    private func requireStarting() throws(AgentFailure) {
        if let failure { throw failure }
        guard phase == .starting else { throw .notRunning }
    }

    // MARK: Catalog

    /// What the session offers, from the three lists as app-server sent them: cleaned,
    /// bounded, and without anything that would have to be changed to be shown or sent.
    /// - Models: visible ones with a plain id, each once.
    /// - Modes: writable modes and bypass only in a trusted folder; plan only when Codex lists it.
    /// - Commands: the enabled skills, by name.
    static func catalog(sessionId: String, models: JSONValue?, modes: JSONValue?, skills: JSONValue?, trusted: Bool) -> SessionCatalog {
        var modelIds: Set<String> = []
        let options = (WireField.array(models, "data") ?? []).compactMap { entry -> AgentModelOption? in
            guard WireField.bool(entry, "hidden") != true, let id = option(entry, "id"), modelIds.insert(id).inserted else { return nil }
            let label = CodexShown.line(WireField.string(entry, "displayName") ?? "", maxLength: CodexShown.nameLength)
            let efforts = (WireField.array(entry, "supportedReasoningEfforts") ?? []).prefix(maxEfforts)
                .compactMap { option($0, "reasoningEffort") }
            return AgentModelOption(
                id: id, label: label.isEmpty ? id : label, efforts: efforts, defaultEffort: option(entry, "defaultReasoningEffort"))
        }
        let offersPlan = (WireField.array(modes, "data") ?? []).contains { WireField.string($0, "mode") == CodexCollaboration.plan.mode }
        let offered: [PermissionMode] = (trusted ? [.rules, .acceptEdits] : [.rules]) + (offersPlan ? [.plan] : []) + (trusted ? [.bypass] : [])
        var names: Set<String> = []
        let listed = (WireField.array(skills, "data") ?? []).prefix(maxSkillFolders).flatMap { WireField.array($0, "skills") ?? [] }
        let commands = listed.prefix(WireField.maxListCount).compactMap { skill -> AgentCommandInfo? in
            guard WireField.bool(skill, "enabled") != false, let name = WireField.string(skill, "name"), isName(name),
                  names.insert(name).inserted
            else { return nil }
            let summary = WireField.string(skill, "shortDescription") ?? WireField.string(skill, "description") ?? ""
            return AgentCommandInfo(
                name: name, summary: CodexShown.line(summary), argumentHint: nil, aliases: [], source: .skill, route: .passthrough,
                changesUserConfig: false)
        }
        return SessionCatalog(sessionId: sessionId, commands: commands, agents: [], models: options, modes: offered, mcp: [])
    }

    /// A model or effort name that is safe to send back as an option, else `nil`.
    private static func option(_ value: JSONValue, _ key: String) -> String? {
        WireField.string(value, key).flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
    }

    /// A name shown and sent exactly as it came: not empty, one word, nothing hidden.
    private static func isName(_ name: String) -> Bool {
        CodexShown.isClean(name, maxLength: CodexShown.nameLength) && !name.contains(where: \.isWhitespace)
    }
}
