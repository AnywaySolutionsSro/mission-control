import Foundation
import MCProtocol

/// One-tap answers from the phone, without an inbound port.
///
/// A push carries ntfy `http` action buttons. Tapping one makes the phone POST a signed
/// token to a second topic on the same ntfy server; this Mac reads that topic over an
/// outbound stream and acts only on tokens that pass every check here:
///
/// 1. well formed and signed by this Mac's Keychain secret (`PhoneTokenSigner`);
/// 2. not expired (ten minutes at most);
/// 3. its nonce was issued by this running host and has not been used: single use, and a
///    restart voids every button already sent;
/// 4. the decision is still pending, its command is byte for byte the one the button was
///    made for (the token carries its SHA-256) and, for an approve, still within `PhoneScope`.
///
/// Both topics are treated as public. Knowing them lets someone see pushes and press the
/// buttons this Mac issued, which is why Approve is only ever issued for what `PhoneScope`
/// allows (a closed list of test runners); it never lets them forge a button or move one
/// to another command. A private or self-hosted ntfy server keeps the buttons to yourself.
public actor PhoneApprovals {
    /// What the service was built from. Unchanged settings keep the running service, and
    /// with it the buttons already on the phone.
    public struct Settings: Equatable, Sendable {
        public let ntfy: NtfyConfig
        public let phone: PhoneApprovalsConfig
    }

    /// What the engine did with a verified verdict.
    public enum Outcome: String, Equatable, Sendable {
        case decided
        /// Unknown, already decided or expired: nothing changes.
        case notPending = "decision no longer pending"
        /// An approve for something only the laptop may approve.
        case notApprovable = "not approvable from the phone"
        /// The decision's command is not the one the button was made for.
        case commandChanged = "not the command the button was made for"
        case failed = "host could not record it"
        /// An approve of a request that no longer read as the push showed it: it was denied.
        case changed = "the request changed, so it was denied"
    }

    public enum Reply: Equatable, Sendable {
        case decided(Verdict)
        case testVerified
        /// Malformed, or not signed by this Mac.
        case invalid
        case expired
        /// Signed by this Mac but not issued by this run of the host.
        case unknownNonce
        case replayed
        case refused(Outcome)
    }

    public enum TestOutcome: Equatable, Sendable {
        /// The test button's token came back and verified.
        case verified
        case timedOut
        /// ntfy did not accept the push.
        case notSent
        /// Phone approvals are not running on this host.
        case unavailable
    }

    typealias Sleep = @Sendable (Duration) async throws -> Void
    /// Applies a verified verdict to a decision whose command has the given hash.
    typealias Decide = @Sendable (_ decision: UUID, _ verdict: Verdict, _ commandHash: String) async -> Outcome

    /// How long a button works.
    public static let tokenLifetime: Int64 = 600
    /// Buttons not yet used or expired. Past this, pushes go out without buttons.
    static let maxOutstanding = 512
    /// The test waits this many seconds for the tap.
    static let testPolls = 120
    static let title = "Octopod"
    static let testText = "Test push. Tap Verify: nothing is approved or denied."
    static let maxTextLength = 200
    /// Refused replies are logged up to this many times, so a flood on the reply topic
    /// (anyone who learns it can post there) cannot fill the log.
    static let maxLoggedRefusals = 50

    private struct Nonce {
        let expiry: Int64
        var used = false
    }

    public nonisolated let settings: Settings
    nonisolated let sleep: Sleep
    private let host: String
    private let signer: PhoneTokenSigner
    private let http: any HTTPPosting
    private let stream: any NtfyStreaming
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let maxOutstanding: Int

    private var nonces: [String: Nonce] = [:]
    private var verifiedTests: Set<UUID> = []
    private var refusals = 0
    private var listener: Task<Void, Never>?
    private var decide: Decide?

    init(
        settings: Settings,
        host: String,
        signer: PhoneTokenSigner,
        http: any HTTPPosting,
        stream: any NtfyStreaming,
        clock: @escaping @Sendable () -> Date,
        sleep: @escaping Sleep,
        log: @escaping @Sendable (String) -> Void,
        maxOutstanding: Int = PhoneApprovals.maxOutstanding
    ) {
        self.settings = settings
        self.host = host
        self.signer = signer
        self.http = http
        self.stream = stream
        self.clock = clock
        self.sleep = sleep
        self.log = log
        self.maxOutstanding = maxOutstanding
    }

    /// The service for `config`, or nil when it is off or cannot run safely: ntfy off or
    /// invalid, the reply topic unsafe or the same as the push topic, or no Keychain secret.
    public static func make(
        config: HostConfig,
        http: any HTTPPosting,
        stream: any NtfyStreaming,
        secrets: any PhoneSecretStoring,
        clock: @escaping @Sendable () -> Date = Date.init,
        log: @escaping @Sendable (String) -> Void
    ) -> PhoneApprovals? {
        make(config: config, http: http, stream: stream, secrets: secrets, clock: clock, sleep: realSleep, log: log)
    }

    static func make(
        config: HostConfig,
        http: any HTTPPosting,
        stream: any NtfyStreaming,
        secrets: any PhoneSecretStoring,
        clock: @escaping @Sendable () -> Date,
        sleep: @escaping Sleep,
        log: @escaping @Sendable (String) -> Void
    ) -> PhoneApprovals? {
        guard config.ntfy.enabled, let phone = config.phone, phone.enabled else { return nil }
        // The reply URL goes into an ntfy `Actions` header unquoted, so it may not contain
        // anything that header treats as syntax.
        let replyURL = config.ntfy.server.appendingPathComponent(phone.replyTopic).absoluteString
        guard let host = config.ntfy.validatedHost, config.ntfy.hasSafeTopic,
              phone.hasSafeTopic, phone.replyTopic != config.ntfy.topic,
              !replyURL.contains(where: { ",;\"' ".contains($0) })
        else {
            log("phone approvals: ntfy settings invalid, staying off")
            return nil
        }
        do {
            return PhoneApprovals(
                settings: Settings(ntfy: config.ntfy, phone: phone), host: host,
                signer: try PhoneSecret.signer(in: secrets), http: http, stream: stream,
                clock: clock, sleep: sleep, log: log)
        } catch {
            log("phone approvals: no signing secret (\(error)), staying off")
            return nil
        }
    }

    static func realSleep(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    // MARK: - Listening

    /// Starts reading the reply topic. `decide` applies a verified verdict.
    func start(decide: @escaping Decide) {
        guard listener == nil else { return }
        self.decide = decide
        let subscriber = NtfySubscriber(
            server: settings.ntfy.server, host: host, topic: settings.phone.replyTopic,
            stream: stream, clock: clock, sleep: sleep, log: log)
        listener = Task {
            await subscriber.run { text in _ = await self.receive(text) }
        }
    }

    /// Stops listening. Buttons already sent stop working.
    func stop() {
        listener?.cancel()
        listener = nil
        decide = nil
        nonces = [:]
    }

    // MARK: - Pushes

    /// The push for a pending decision: Approve and Deny, or Deny alone (`PhoneScope`).
    func push(_ record: DecisionRecord, project: String, hookInProject: Bool) async {
        let offer = PhoneScope.offer(for: record, project: project, hookInProject: hookInProject)
        let approve: [(String, PhoneVerdict)] = offer.mayApprove ? [("Approve", .allow)] : []
        await post(
            offer.text, decision: record.id, command: record.detail, notes: record.notes, buttons: approve + [("Deny", .deny)])
    }

    /// Sends a push whose only button proves the round trip (phone → ntfy → this Mac →
    /// signature, expiry and single-use checks) and waits for the tap. Decides nothing.
    public func runTest() async -> TestOutcome {
        let id = UUID()
        verifiedTests = []
        guard await post(Self.testText, decision: id, command: "", buttons: [("Verify", .test)]) else { return .notSent }
        var polls = 0
        while !verifiedTests.contains(id) {
            guard polls < Self.testPolls, (try? await sleep(.seconds(1))) != nil else { return .timedOut }
            polls += 1
        }
        return .verified
    }

    @discardableResult
    private func post(
        _ text: String, decision: UUID, command: String, notes: [String] = [],
        buttons: [(label: String, verdict: PhoneVerdict)]
    ) async -> Bool {
        let hash = PhoneToken.commandHash(of: command, notes: notes)
        let now = Int64(clock().timeIntervalSince1970)
        nonces = nonces.filter { $0.value.expiry > now }
        var headers = ["Title": Self.title]
        if nonces.count + buttons.count <= maxOutstanding {
            headers["Actions"] = buttons
                .map { action($0.label, token: mint(decision, $0.verdict, expiry: now + Self.tokenLifetime, command: hash)) }
                .joined(separator: "; ")
        } else {
            log("phone approvals: too many open buttons, push sent without them")
        }
        let body = Data(TextSanitizer.plain(text, maxLength: Self.maxTextLength).utf8)
        do {
            let status = try await http.post(
                settings.ntfy.server.appendingPathComponent(settings.ntfy.topic), body: body, headers: headers)
            guard (200..<300).contains(status) else {
                log("ntfy: \(host) answered HTTP \(status)")
                return false
            }
            return true
        } catch {
            log("ntfy: request to \(host) failed")
            return false
        }
    }

    private func mint(_ decision: UUID, _ verdict: PhoneVerdict, expiry: Int64, command: String) -> String {
        let token = PhoneToken(
            decision: decision, verdict: verdict, expiry: expiry, nonce: PhoneToken.makeNonce(), command: command)
        nonces[token.nonce] = Nonce(expiry: expiry)
        return signer.sign(token)
    }

    /// One ntfy `http` action. The URL and the token contain no comma, semicolon or quote
    /// (validated server, `[A-Za-z0-9_-]` topic, base64url token), so nothing needs quoting.
    private func action(_ label: String, token: String) -> String {
        let url = settings.ntfy.server.appendingPathComponent(settings.phone.replyTopic).absoluteString
        return "http, \(label), \(url), method=POST, body=\(token), clear=true"
    }

    // MARK: - Replies

    /// Handles one message from the reply topic. Anyone may have written it.
    @discardableResult
    func receive(_ text: String) async -> Reply {
        guard let token = signer.verify(text) else { return refuse(.invalid) }
        guard token.expiry > Int64(clock().timeIntervalSince1970) else { return refuse(.expired) }
        guard let nonce = nonces[token.nonce] else { return refuse(.unknownNonce) }
        guard !nonce.used else { return refuse(.replayed) }
        // Spent before anything else happens, so a second copy arriving meanwhile is a replay.
        nonces[token.nonce]?.used = true
        switch token.verdict {
        case .test:
            verifiedTests.insert(token.decision)
            return .testVerified
        case .allow:
            return await apply(.allow, to: token)
        case .deny:
            return await apply(.deny, to: token)
        }
    }

    private func apply(_ verdict: Verdict, to token: PhoneToken) async -> Reply {
        let decision = token.decision
        let outcome = await decide?(decision, verdict, token.command) ?? .failed
        guard outcome == .decided else { return refuse(.refused(outcome)) }
        log("phone approvals: decision \(decision) answered from the phone (\(verdict.rawValue))")
        return .decided(verdict)
    }

    /// Never logs the reply itself.
    private func refuse(_ reply: Reply) -> Reply {
        refusals += 1
        if refusals <= Self.maxLoggedRefusals {
            log("phone approvals: reply refused (\(reply))")
        } else if refusals == Self.maxLoggedRefusals + 1 {
            log("phone approvals: more replies refused, no longer logged")
        }
        return reply
    }

    // MARK: - Test hooks

    var outstandingNonces: Int { nonces.count }
    var isListening: Bool { listener != nil }
}
