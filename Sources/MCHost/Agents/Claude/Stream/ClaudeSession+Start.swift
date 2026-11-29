import Foundation
import MCProtocol

/// Starting a session: the launch or the attach, and the handshake.
extension ClaudeSession {
    /// Spawns the process and completes the handshake, then emits `ready` (not for a fork,
    /// whose conversation id only its first `system/init` names) and `catalog`. A transport
    /// that attached to a process that was already running is asked for its replay first:
    /// the session is then restored from it, no `initialize` is sent, and the live stream is
    /// read only after the last record. On a failure the process is stopped before this
    /// throws; a process that was already running is let go of instead (`refuseStart`).
    public func start() async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            note("launch failed")
            ended(Self.lostExit)
            throw .launchFailed("spawn")
        }
        stream = lines
        // Until the transport says it launched the process, it may have been running before.
        var attached = true
        do {
            let replay = try await journaled()
            attached = replay != nil
            if let replay {
                try fold(replay, gone: await durable?.failure() == .gone)
                // A process the journal says has exited is asked and read no more.
                if phase == .running {
                    settle()
                    pump = Task { await self.run(lines) }
                    await secure(through: pinSeq)
                }
            } else {
                pump = Task { await self.run(lines) }
                try await handshake()
                await secure(through: nil)
            }
        } catch {
            await refuseStart(error, attached: attached)
            throw error
        }
    }

    /// A start that failed, before the failure is thrown.
    /// - A process this start launched is stopped.
    /// - A process that was already running (`attached`) is stopped only when it must not
    ///   run at all: an API key would be billed, or it is in bypass without having been
    ///   launched in it. For any other failure the session lets go of it (`detach`): that
    ///   this host cannot restore it is no reason to end what may be a running turn.
    func refuseStart(_ error: AgentFailure, attached: Bool) async {
        if error == .apiKeyInUse { failure = error }
        note("handshake failed: \(Self.code(of: error))")
        guard !attached || Self.mustStop(error) else { return await detach() }
        await halt(interruptFirst: false, grace: .zero)
    }

    /// The failures after which a process that was already running is stopped.
    static func mustStop(_ error: AgentFailure) -> Bool {
        error == .apiKeyInUse || error == .refused(bypassNotLaunched)
    }

    /// An `initialize` reply that passed every check.
    struct Handshake {
        let reply: ClaudeInitializeReply
        let version: AgentVersion
        let mode: PermissionMode
    }

    /// Sends `initialize` and waits for the reading task to have judged the reply.
    func handshake() async throws(AgentFailure) {
        let id = correlator.next()
        handshakeId = id
        do {
            _ = try await control(.initialize, id: id)
        } catch {
            throw failure ?? .handshakeFailed(Self.code(of: error))
        }
        if let handshakeRefusal { throw handshakeRefusal }
    }

    /// The `initialize` reply, judged where it is read: `ready` and `catalog` go out before
    /// anything the process writes after it. A reply that fails a check is kept for `start()`.
    func shake(_ raw: JSONValue) {
        do throws(AgentFailure) {
            let shaken = try Self.checked(raw, launched: spec.mode)
            phase = .running
            announce(shaken)
        } catch {
            handshakeRefusal = error
        }
    }

    /// What the reply must say, in this order: it is readable, the version is supported, the
    /// account is a subscription, the mode is one the launch could have produced.
    static func checked(_ raw: JSONValue, launched: PermissionMode) throws(AgentFailure) -> Handshake {
        guard let reply = ClaudeInitializeReply(raw) else { throw .handshakeFailed("unreadable reply") }
        guard let version = reply.version.flatMap(AgentVersion.parse) else {
            throw .versionUnsupported(found: unknownVersion, supported: supportedVersions)
        }
        guard version >= ClaudeLaunch.minimumVersion else {
            throw .versionUnsupported(found: version.description, supported: supportedVersions)
        }
        guard reply.apiProvider == firstPartyProvider, reply.subscription != nil else { throw .apiKeyInUse }
        guard let mode = mode(reply.permissionMode, launched: launched) else {
            throw reply.permissionMode == bypassModeValue
                ? .refused(bypassNotLaunched) : .handshakeFailed("unexpected permission mode")
        }
        return Handshake(reply: reply, version: version, mode: mode)
    }

    /// The mode a reply reports. `nil` when it names one Octopod does not know, or bypass in
    /// a session that was not launched in bypass. A reply that names none has the launched one.
    static func mode(_ reported: String?, launched: PermissionMode) -> PermissionMode? {
        guard let reported else { return launched }
        let known = PermissionMode.allCases.first { ClaudeLaunch.modeValue($0) == reported }
        return known == .bypass && launched != .bypass ? nil : known
    }

    func announce(_ shaken: Handshake) {
        let reply = shaken.reply
        mapper.subscription = reply.subscription
        var events: [AgentEvent] = []
        if let conversation = launchedConversation {
            let model = spec.model.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
            mapper.readyAnnounced(model: model, conversation: conversation)
            events.append(.ready(AgentReady(
                conversationId: conversation, model: model, mode: shaken.mode, cliVersion: shaken.version.description,
                subscription: reply.subscription.map { TextSanitizer.plain($0, maxLength: ClaudeEventMapper.maxSubscriptionLength) })))
        }
        let listed = ClaudeCatalog.Listing(reply)
        listing = listed
        events.append(.catalog(ClaudeCatalog.make(sessionId: spec.sessionId, listing: listed, mcp: servers, launched: spec.mode)))
        emit(events)
    }

    /// The conversation the first `system/init` must name. `nil` for a fork: its id is new.
    var launchedConversation: String? {
        switch spec.conversation {
        case .new(let id), .resume(let id): id
        case .fork: nil
        }
    }
}
