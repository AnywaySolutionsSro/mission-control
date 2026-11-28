import Foundation
import MCProtocol
import Security
import Synchronization
import Testing
@testable import MCHost

private let secret = Data((0..<32).map { UInt8($0) })
private let decision = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000BEEF")!
private let nonce = "AAAAAAAAAAAAAAAAAAAAAA"

private func signer(_ secret: Data = secret) -> PhoneTokenSigner {
    PhoneTokenSigner(secret: secret)!
}

private func token(_ verdict: PhoneVerdict = .allow, expiry: Int64 = 1_800_000_600) -> PhoneToken {
    PhoneToken(decision: decision, verdict: verdict, expiry: expiry, nonce: nonce)
}

@Suite struct PhoneTokenTests {
    @Test func signedTokensVerifyForEveryVerdict() {
        for verdict in PhoneVerdict.allCases {
            let text = signer().sign(token(verdict))
            #expect(signer().verify(text) == token(verdict))
        }
    }

    @Test func theWireFormIsFixedWidthAsciiWithNothingToQuote() {
        let text = signer().sign(token())
        #expect(text.hasPrefix("mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.1800000600.\(nonce)."))
        #expect(text.utf8.count == 120)
        #expect(text.utf8.count <= PhoneTokenSigner.maxTokenBytes)
        #expect(text.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil)
    }

    @Test func theSecretMustBeExactly32Bytes() {
        #expect(PhoneTokenSigner(secret: Data(count: 31)) == nil)
        #expect(PhoneTokenSigner(secret: Data(count: 33)) == nil)
        #expect(PhoneTokenSigner(secret: Data()) == nil)
        #expect(PhoneTokenSigner(secret: Data(count: 32)) != nil)
    }

    @Test func aDenyTokenCannotBecomeAnApprove() {
        let deny = signer().sign(token(.deny))
        let swapped = deny.replacingOccurrences(of: ".d.", with: ".a.")
        #expect(swapped != deny)
        #expect(signer().verify(swapped) == nil)
        // Nor by borrowing the signature of a different token.
        let approveMac = signer().sign(token(.allow, expiry: 1)).split(separator: ".").last!
        let grafted = deny.split(separator: ".").dropLast().joined(separator: ".") + "." + approveMac
        #expect(signer().verify(grafted) == nil)
    }

    @Test func everyTamperedFieldIsRefused() {
        let parts = signer().sign(token()).split(separator: ".").map(String.init)
        let replacements: [(Int, String)] = [
            (0, "mc2"),
            (1, UUID().uuidString.lowercased()),
            (2, "d"),
            (3, "1800009999"),
            (4, "BBBBBBBBBBBBBBBBBBBBBB"),
            (5, String(parts[5].reversed())),
        ]
        for (index, value) in replacements {
            var changed = parts
            changed[index] = value
            #expect(signer().verify(changed.joined(separator: ".")) == nil, "field \(index)")
        }
    }

    @Test func everySingleBitFlipIsRefused() {
        let text = signer().sign(token())
        var bytes = Array(text.utf8)
        for index in bytes.indices {
            bytes[index] ^= 1
            #expect(signer().verify(String(decoding: bytes, as: UTF8.self)) == nil, "byte \(index)")
            bytes[index] ^= 1
        }
        #expect(signer().verify(String(decoding: bytes, as: UTF8.self)) == token())
    }

    @Test func theSignatureHasOneSpelling() {
        // The last base64 character carries two unused bits; setting them must not verify.
        let text = signer().sign(token())
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let last = alphabet.firstIndex(of: text.last!)!
        #expect(last % 4 == 0)
        for spare in 1...3 {
            #expect(signer().verify(String(text.dropLast()) + String(alphabet[last + spare])) == nil)
        }
    }

    @Test func aWrongSecretIsRefused() {
        let other = Data((0..<32).map { UInt8(255 - $0) })
        #expect(signer(other).verify(signer().sign(token())) == nil)
        #expect(signer().verify(signer(other).sign(token())) == nil)
    }

    @Test func truncatedPaddedAndOversizedTokensAreRefused() {
        let text = signer().sign(token())
        for length in 0..<text.count {
            #expect(signer().verify(String(text.prefix(length))) == nil, "prefix \(length)")
        }
        #expect(signer().verify(text + "A") == nil)
        #expect(signer().verify(text + "=") == nil)
        #expect(signer().verify(" " + text) == nil)
        #expect(signer().verify(text + "\n") == nil)
        #expect(signer().verify(text + ".x") == nil)
        #expect(signer().verify("") == nil)
        #expect(signer().verify(String(repeating: ".", count: 5)) == nil)
        #expect(signer().verify(String(repeating: "A", count: 1_000_000)) == nil)
        #expect(signer().verify(String(repeating: "é", count: 100)) == nil)
    }

    /// Fields this host would never write, even though the signature over them is right.
    @Test(arguments: [
        "mc2.0a1b2c3d-0000-4000-8000-00000000beef.a.1800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0A1B2C3D-0000-4000-8000-00000000BEEF.a.1800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.not-a-uuid.a.1800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.x.1800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.01800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.+1800000600.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.1800000600000.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.soon.AAAAAAAAAAAAAAAAAAAAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.1800000600.AAAA",
        "mc1.0a1b2c3d-0000-4000-8000-00000000beef.a.1800000600.AAAAAAAAAAAAAAAAAAAA+/",
    ])
    func correctlySignedButMalformedFieldsAreRefused(_ signed: String) {
        #expect(signer().verify(signer().seal(signed)) == nil)
    }

    @Test func aCanonicalSealedStringVerifies() {
        let signed = "mc1.0a1b2c3d-0000-4000-8000-00000000beef.t.-5.AAAAAAAAAAAAAAAAAAAAAA"
        #expect(signer().verify(signer().seal(signed)) == PhoneToken(decision: decision, verdict: .test, expiry: -5, nonce: nonce))
    }

    @Test func noncesAre16RandomBytes() {
        var seen = Set<String>()
        for _ in 0..<500 {
            let nonce = PhoneToken.makeNonce()
            #expect(nonce.utf8.count == PhoneTokenSigner.nonceLength)
            #expect(Base64URL.decode(nonce)?.count == PhoneToken.nonceByteCount)
            seen.insert(nonce)
        }
        #expect(seen.count == 500)
    }

    @Test func base64URLRoundTripsWithoutPaddingOrReservedCharacters() {
        for count in 0..<40 {
            let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 251) })
            let text = Base64URL.encode(data)
            #expect(!text.contains("=") && !text.contains("+") && !text.contains("/"))
            #expect(Base64URL.decode(text) == data)
        }
        #expect(Base64URL.encode(Data([0xFB, 0xFF])) == "-_8")
        #expect(Base64URL.decode("-_8") == Data([0xFB, 0xFF]))
        #expect(Base64URL.decode("-_8=") == nil)
        #expect(Base64URL.decode("+/8") == nil)
        #expect(Base64URL.decode("A") == nil)
        #expect(Base64URL.decode("a b") == nil)
    }
}

// MARK: - The secret

/// An in-memory Keychain: one item per (service, account).
final class FakeKeychain: Sendable {
    struct State {
        var items: [String: Data] = [:]
        var copyStatus: OSStatus?
        var addStatus: OSStatus?
        var deleteStatus: OSStatus?
        var returnsWrongType = false
        var added: [[String: String]] = []
    }

    let state = Mutex(State())

    private static func key(_ query: CFDictionary) -> String {
        let fields = query as NSDictionary
        return "\(fields[kSecAttrService] as? String ?? "")/\(fields[kSecAttrAccount] as? String ?? "")"
    }

    var api: KeychainAPI {
        KeychainAPI(
            copy: { query, result in
                self.state.withLock { state in
                    if let status = state.copyStatus { return status }
                    guard let data = state.items[Self.key(query)] else { return errSecItemNotFound }
                    result?.pointee = state.returnsWrongType ? ("text" as CFString) : (data as CFData)
                    return errSecSuccess
                }
            },
            add: { attributes, _ in
                self.state.withLock { state in
                    if let status = state.addStatus { return status }
                    let fields = attributes as NSDictionary
                    state.items[Self.key(attributes)] = fields[kSecValueData] as? Data
                    state.added.append([
                        "accessible": fields[kSecAttrAccessible] as? String ?? "",
                        "synchronizable": String(describing: fields[kSecAttrSynchronizable] ?? "missing"),
                        "class": fields[kSecClass] as? String ?? "",
                    ])
                    return errSecSuccess
                }
            },
            delete: { query in
                self.state.withLock { state in
                    if let status = state.deleteStatus { return status }
                    return state.items.removeValue(forKey: Self.key(query)) == nil ? errSecItemNotFound : errSecSuccess
                }
            }
        )
    }
}

/// A secret store in memory, for everything above the Keychain.
final class MemorySecrets: PhoneSecretStoring, Sendable {
    struct Unavailable: Error {}

    let stored: Mutex<Data?>
    let fails: Bool

    init(_ secret: Data? = nil, fails: Bool = false) {
        stored = Mutex(secret)
        self.fails = fails
    }

    func load() throws -> Data? {
        if fails { throw Unavailable() }
        return stored.withLock { $0 }
    }

    func save(_ secret: Data) throws {
        stored.withLock { $0 = secret }
    }
}

@Suite struct PhoneSecretTests {
    @Test func theSystemKeychainCallsAreTheDefault() {
        // Built, never called: tests do not touch the real Keychain.
        _ = KeychainAPI.system
        _ = KeychainSecretStore()
        #expect(KeychainSecretStore.service == "app.missioncontrol.MissionControl.phone-approvals")
    }

    @Test func savesThenLoadsAsADeviceOnlyUnsyncedGenericPassword() throws {
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(api: keychain.api, service: "test.service")
        #expect(try store.load() == nil)
        try store.save(secret)
        #expect(try store.load() == secret)
        let added = try #require(keychain.state.withLock { $0.added.first })
        #expect(added["accessible"] == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(added["synchronizable"] == "0")
        #expect(added["class"] == (kSecClassGenericPassword as String))
        #expect(keychain.state.withLock { $0.items.keys.sorted() } == ["test.service/hmac-sha256-secret"])
    }

    @Test func savingReplacesTheEarlierSecret() throws {
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(api: keychain.api)
        try store.save(Data(count: 32))
        try store.save(secret)
        #expect(try store.load() == secret)
        #expect(keychain.state.withLock { $0.items.count } == 1)
    }

    @Test func keychainFailuresAreThrownWithTheirStatus() throws {
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(api: keychain.api)
        keychain.state.withLock { $0.copyStatus = errSecInteractionNotAllowed }
        #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) { try store.load() }
        keychain.state.withLock { $0.deleteStatus = errSecAuthFailed }
        #expect(throws: KeychainError(status: errSecAuthFailed)) { try store.save(secret) }
        keychain.state.withLock {
            $0.deleteStatus = nil
            $0.addStatus = errSecDuplicateItem
        }
        #expect(throws: KeychainError(status: errSecDuplicateItem)) { try store.save(secret) }
    }

    @Test func anItemOfTheWrongTypeReadsAsMissing() throws {
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(api: keychain.api)
        try store.save(secret)
        keychain.state.withLock { $0.returnsWrongType = true }
        #expect(try store.load() == nil)
    }

    @Test func aStoredSecretIsReused() throws {
        let secrets = MemorySecrets(secret)
        let text = try PhoneSecret.signer(in: secrets).sign(token())
        #expect(signer().verify(text) == token())
        #expect(secrets.stored.withLock { $0 } == secret)
    }

    @Test func aMissingSecretIsCreatedRandomAndStoredFirst() throws {
        let first = MemorySecrets()
        let second = MemorySecrets()
        let text = try PhoneSecret.signer(in: first).sign(token())
        _ = try PhoneSecret.signer(in: second)
        let created = try #require(first.stored.withLock { $0 })
        #expect(created.count == 32)
        #expect(created != second.stored.withLock { $0 })
        #expect(signer(created).verify(text) == token())
        // The next start signs with the same secret.
        #expect(try PhoneSecret.signer(in: first).verify(text) == token())
    }

    @Test func aStoredSecretOfTheWrongSizeIsReplaced() throws {
        let secrets = MemorySecrets(Data(count: 5))
        _ = try PhoneSecret.signer(in: secrets)
        #expect(secrets.stored.withLock { $0 }?.count == 32)
    }

    @Test func anUnreadableStoreThrows() {
        #expect(throws: MemorySecrets.Unavailable.self) { try PhoneSecret.signer(in: MemorySecrets(fails: true)) }
    }
}

// MARK: - Config

@Suite struct PhoneApprovalsConfigTests {
    @Test func generatedConfigIsOffWithARandomReplyTopicAndTwoMinutes() {
        let first = PhoneApprovalsConfig.generate()
        let second = PhoneApprovalsConfig.generate()
        #expect(!first.enabled)
        #expect(first.replyTopic.wholeMatch(of: /mc-[a-z2-7]{32}/) != nil)
        #expect(first.replyTopic != second.replyTopic)
        #expect(first.delaySeconds == 120)
        #expect(first.delay == .seconds(120))
        #expect(first.hasSafeTopic)
    }

    @Test func theDelayIsClamped() {
        #expect(PhoneApprovalsConfig(enabled: true, replyTopic: "r", delaySeconds: -5).delay == .zero)
        #expect(PhoneApprovalsConfig(enabled: true, replyTopic: "r", delaySeconds: 0).delay == .zero)
        #expect(PhoneApprovalsConfig(enabled: true, replyTopic: "r", delaySeconds: 999_999).delay == .seconds(3_600))
    }

    @Test func unsafeReplyTopicsAreRecognised() {
        #expect(!PhoneApprovalsConfig(enabled: true, replyTopic: "a/b").hasSafeTopic)
        #expect(!PhoneApprovalsConfig(enabled: true, replyTopic: "").hasSafeTopic)
    }

    @Test func aConfigFileWithoutThePhoneSectionStillLoads() throws {
        let old = #"{"projectRoots":["~/code"],"ntfy":{"server":"https://ntfy.sh","topic":"mc-t","enabled":true},"claudePath":"/c","tmuxPath":"/t"}"#
        let config = try JSONDecoder().decode(HostConfig.self, from: Data(old.utf8))
        #expect(config.phone == nil)
        var edited = config
        edited.phone = PhoneApprovalsConfig(enabled: true, replyTopic: "mc-reply", delaySeconds: 30)
        let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(edited))
        #expect(decoded == edited)
    }
}

// MARK: - Risk scoping

private func record(
    tool: String = "Bash",
    detail: String = "npm test",
    headline: String? = nil,
    ruleReason: String? = HostEngine.undecidedReason,
    status: DecisionStatus = .pending,
    truncated: Bool = false
) -> DecisionRecord {
    DecisionRecord(
        id: UUID(), sessionId: "s-1", requestId: UUID().uuidString, toolName: tool,
        headline: headline ?? "demo · \(tool): \(detail)", detail: detail, status: status, decidedBy: nil,
        reason: nil, createdAt: Date(), decidedAt: nil, ruleReason: ruleReason, detailTruncated: truncated
    )
}

@Suite struct PhoneScopeTests {
    @Test(arguments: [
        "npm test", "swift build -c release", "make lint && make test", "python3 scripts/gen.py --out build/x.json",
        "ls -la Sources | wc -l", "git commit -m \"fix: typo\"", "./scripts/check.sh",
    ])
    func shortInProjectCommandsTheRulesDidNotEscalateMayBeApproved(_ command: String) {
        let record = record(detail: command)
        #expect(PhoneScope.mayApprove(record))
        #expect(PhoneScope.offer(for: record, project: "demo") == PhoneScope.Offer(text: "demo · Bash: \(command)", mayApprove: true))
    }

    @Test(arguments: [
        "git push", "rm -r", "read of sensitive path", "sudo", "edit outside project", "command too long", "curl upload",
    ])
    func whateverTheRulesEscalatedIsDenyOnlyAndShowsNoCommand(_ reason: String) {
        let record = record(detail: "npm test", ruleReason: reason)
        #expect(!PhoneScope.mayApprove(record))
        let offer = PhoneScope.offer(for: record, project: "demo")
        #expect(offer == PhoneScope.Offer(text: "demo · Bash needs you — open on laptop to approve", mayApprove: false))
        #expect(!offer.text.contains("npm"))
    }

    @Test func aRecordWithoutARuleReasonIsDenyOnly() {
        #expect(!PhoneScope.mayApprove(record(ruleReason: nil)))
    }

    @Test(arguments: ["Read", "Write", "Edit", "WebFetch", "WebSearch", "mcp__db__query", "Task"])
    func onlyBashIsEverApprovable(_ tool: String) {
        let record = record(tool: tool, detail: "x")
        #expect(!PhoneScope.mayApprove(record))
        #expect(PhoneScope.offer(for: record, project: "demo").text == "demo · \(tool) needs you — open on laptop to approve")
    }

    @Test func decidedExpiredAndTruncatedRecordsAreNotApprovable() {
        for status in [DecisionStatus.allowed, .denied, .expired] {
            #expect(!PhoneScope.mayApprove(record(status: status)))
        }
        #expect(!PhoneScope.mayApprove(record(truncated: true)))
    }

    @Test func theWholeCommandMustBeVisibleInThePush() {
        #expect(!PhoneScope.mayApprove(record(detail: "")))
        // Too long to show.
        let long = "npm run " + String(repeating: "a", count: 80)
        #expect(!PhoneScope.mayApprove(record(detail: long)))
        #expect(PhoneScope.mayApprove(record(detail: String(repeating: "a", count: PhoneScope.maxCommandLength))))
        // Hidden or collapsed characters: what is shown is not what runs.
        for hidden in ["npm test\nrm x", "npm  test", "npm test\u{200B}", "npm test\u{1B}[0m", " npm test", "npm\ttest"] {
            #expect(!PhoneScope.mayApprove(record(detail: hidden, headline: "demo · Bash: npm test")), "\(hidden.debugDescription)")
        }
        // The headline shows something else, or was cut.
        #expect(!PhoneScope.mayApprove(record(detail: "npm test", headline: "demo · Bash: npm tes…")))
        #expect(!PhoneScope.mayApprove(record(detail: "npm test", headline: "demo · Bash: ls")))
        #expect(!PhoneScope.mayApprove(record(detail: "npm test", headline: "npm test")))
    }

    @Test(arguments: [
        "cat /etc/hosts", "ls ~", "ls ~/Documents", "cat ../other/file", "cat a/../../b", "echo $HOME", "echo `id`",
        "echo hi > out.txt", "sort < in.txt", "cp a \\/tmp", "tool --out=/tmp/x", "cc -I/usr/include x.c", "tar -C .. x",
        "env X=/bin/sh run", "a;/bin/sh", "(cd /; ls)", "x|/bin/sh", "x&&/bin/sh", "echo \"/etc/passwd\"", "echo '/x'",
        "scp a host:/x",
    ])
    func commandsThatCouldReachOutsideTheProjectAreDenyOnly(_ command: String) {
        #expect(!PhoneScope.staysInProject(command))
        #expect(!PhoneScope.mayApprove(record(detail: command)))
    }

    @Test(arguments: [
        "export API_TOKEN=abc", "curl -H 'Authorization: x' api", "mysql --password=hunter2", "echo sk-ant-123",
        "gh auth login --with-token", "echo ghp_abcdef", "aws configure set AKIAIOSFODNN7EXAMPLE", "open https://x.test",
        "echo 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b", "echo c2VjcmV0LXZhbHVlLTEyMzQ1Njc4OTA=", "cat private.pem",
        "echo PWD", "use my-secret",
    ])
    func anythingThatLooksLikeACredentialIsDenyOnlyAndNeverSent(_ command: String) {
        #expect(PhoneScope.looksSecret(command))
        let record = record(detail: command)
        #expect(!PhoneScope.mayApprove(record))
        #expect(PhoneScope.offer(for: record, project: "demo").text == "demo · Bash needs you — open on laptop to approve")
    }

    @Test func ordinaryWordsAndLongPlainNamesAreNotSecrets() {
        #expect(!PhoneScope.looksSecret("npm test"))
        #expect(!PhoneScope.looksSecret("swift test --filter HostEngineFinalWaveTestsAndMoreNames"))
        #expect(!PhoneScope.looksSecret("echo 123456789012345678901234567890"))
        #expect(!PhoneScope.looksSecret("run a1b2c3"))
    }
}
