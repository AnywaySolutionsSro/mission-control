import Foundation
import Security
import Testing
@testable import MCHost

/// A key of the real shape (`sk-ant-api03-…`), never a real key.
let sampleKey = "sk-ant-api03-" + String(repeating: "Ab3_-", count: 18) + "WXYZ"
let otherKey = "sk-ant-api03-" + String(repeating: "zQ9", count: 30) + "9876"

/// Records every Keychain call and answers with fixed statuses.
final class RecordingKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(call: String, query: [String: Any], changes: [String: Any])] = []
    var updateStatus: OSStatus = errSecSuccess
    var addStatus: OSStatus = errSecSuccess
    var deleteStatus: OSStatus = errSecSuccess
    var copyResult: (status: OSStatus, data: Data?) = (errSecItemNotFound, nil)

    var calls: [(call: String, query: [String: Any], changes: [String: Any])] {
        lock.withLock { recorded }
    }

    private func record(_ call: String, _ query: [String: Any], _ changes: [String: Any] = [:]) {
        lock.withLock { recorded.append((call, query, changes)) }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        record("add", attributes)
        return addStatus
    }

    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        record("update", query, changes)
        return updateStatus
    }

    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        record("copy", query)
        return copyResult
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        record("delete", query)
        return deleteStatus
    }
}

/// A keychain file of its own, deleted afterwards: the user's keychains are never touched.
final class ThrowawayKeychain {
    let keychain: SecKeychain
    let path: String

    init() throws {
        path = NSTemporaryDirectory() + "mc-test-\(UUID().uuidString).keychain-db"
        var created: SecKeychain?
        let password = "throwaway"
        let status = SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &created)
        keychain = try #require(created, "SecKeychainCreate failed with \(status)")
    }

    deinit {
        SecKeychainDelete(keychain)
        try? FileManager.default.removeItem(atPath: path)
    }

    var store: KeychainAPIKeyStore {
        KeychainAPIKeyStore(backend: SystemKeychain(confinedTo: keychain))
    }
}

@Suite struct AnthropicAPIKeyTests {
    @Test func aKeyOfTheRightShapeIsAcceptedAndTrimmed() {
        #expect(AnthropicAPIKey.validated(sampleKey) == sampleKey)
        #expect(AnthropicAPIKey.validated("  \(sampleKey)\n") == sampleKey)
        #expect(AnthropicAPIKey.hint(sampleKey) == "WXYZ")
    }

    static let filler: String = String(repeating: "a", count: 40)
    static let malformed: [String] = [
        "",
        "sk-proj-" + filler + filler,                 // an OpenAI key
        "sk-ant-short",                               // too short
        "sk-ant-" + String(repeating: "a", count: 250), // too long
        "sk-ant-api03-" + filler + " b",              // a space inside
        "sk-ant-api03-" + filler + "é",               // not ASCII
        "sk-ant-api03-" + filler + "\u{0}",           // a control character
        "SK-ANT-api03-" + filler,                     // wrong prefix case
    ]

    @Test(arguments: malformed)
    func malformedKeysAreRefused(_ key: String) {
        #expect(AnthropicAPIKey.validated(key) == nil)
    }
}

@Suite struct KeychainAPIKeyStoreTests {
    @Test func theItemIsAThisDeviceOnlyGenericPasswordNeverSynced() throws {
        let recorder = RecordingKeychain()
        recorder.updateStatus = errSecItemNotFound
        try KeychainAPIKeyStore(backend: recorder).store(sampleKey)
        #expect(recorder.calls.map(\.call) == ["update", "add"])
        let added = recorder.calls[1].query
        #expect(added[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(added[kSecAttrService as String] as? String == "app.missioncontrol.supervisor")
        #expect(added[kSecAttrAccount as String] as? String == "anthropic-api-key")
        #expect(added[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(added[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(added[kSecValueData as String] as? Data == Data(sampleKey.utf8))
        #expect(added[kSecAttrLabel as String] as? String == "AI Mission Control supervisor API key")
    }

    @Test func storingAgainUpdatesTheItemInPlaceWithTheSameProtection() throws {
        let recorder = RecordingKeychain()
        try KeychainAPIKeyStore(backend: recorder).store(otherKey)
        #expect(recorder.calls.map(\.call) == ["update"])
        let update = recorder.calls[0]
        #expect(update.query[kSecValueData as String] == nil)
        #expect(update.query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(update.changes[kSecValueData as String] as? Data == Data(otherKey.utf8))
        #expect(update.changes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    @Test func anInvalidKeyNeverReachesTheKeychain() {
        let recorder = RecordingKeychain()
        #expect(throws: APIKeyStoreError.invalidKey) { try KeychainAPIKeyStore(backend: recorder).store("sk-ant-oops") }
        #expect(recorder.calls.isEmpty)
    }

    @Test func keychainFailuresAreReported() {
        let recorder = RecordingKeychain()
        recorder.updateStatus = errSecInteractionNotAllowed
        let store = KeychainAPIKeyStore(backend: recorder)
        #expect(throws: APIKeyStoreError.keychain(errSecInteractionNotAllowed)) { try store.store(sampleKey) }
        recorder.updateStatus = errSecItemNotFound
        recorder.addStatus = errSecDuplicateItem
        #expect(throws: APIKeyStoreError.keychain(errSecDuplicateItem)) { try store.store(sampleKey) }
        recorder.deleteStatus = errSecAuthFailed
        #expect(throws: APIKeyStoreError.keychain(errSecAuthFailed)) { try store.delete() }
        recorder.deleteStatus = errSecItemNotFound
        #expect(throws: Never.self) { try store.delete() }
    }

    @Test func readingAsksForOneItemsDataAndTrustsOnlyAKeyShapedValue() async {
        let recorder = RecordingKeychain()
        let store = KeychainAPIKeyStore(backend: recorder)
        #expect(!store.hasKey())
        let query = recorder.calls[0].query
        #expect(query[kSecReturnData as String] as? Bool == true)
        #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)

        recorder.copyResult = (errSecSuccess, Data(sampleKey.utf8))
        #expect(store.hasKey())
        #expect(store.keyHint() == "WXYZ")
        #expect(await store.apiKey() == sampleKey)

        for result: (OSStatus, Data?) in [
            (errSecSuccess, nil),
            (errSecSuccess, Data([0xFF, 0xFE])),
            (errSecSuccess, Data("not a key".utf8)),
            (errSecInteractionNotAllowed, Data(sampleKey.utf8)),
        ] {
            recorder.copyResult = result
            #expect(store.keyHint() == nil)
            #expect(await store.apiKey() == nil)
        }
    }

    @Test func theDefaultKeychainAddsNoScope() {
        let system = SystemKeychain()
        let query: [String: Any] = [kSecAttrAccount as String: "a"]
        #expect(system.matching(query).count == 1)
        #expect(system.creating(query).count == 1)
    }

    // MARK: Against a real, throwaway keychain file

    @Test func aThrowawayKeychainStoresReadsOverwritesAndDeletes() async throws {
        let throwaway = try ThrowawayKeychain()
        let store = throwaway.store
        #expect(!store.hasKey())
        #expect(throws: Never.self) { try store.delete() } // nothing there yet

        try store.store(sampleKey)
        #expect(store.hasKey())
        #expect(store.keyHint() == "WXYZ")
        #expect(await store.apiKey() == sampleKey)

        try store.store(otherKey)
        #expect(await store.apiKey() == otherKey)
        #expect(store.keyHint() == "9876")

        #expect(throws: APIKeyStoreError.invalidKey) { try store.store("hunter2") }
        #expect(await store.apiKey() == otherKey)

        try store.delete()
        #expect(!store.hasKey())
        #expect(await store.apiKey() == nil)
    }

    @Test func theItemLandsInTheThrowawayKeychainUnderItsServiceAndAccount() throws {
        let throwaway = try ThrowawayKeychain()
        try throwaway.store.store(sampleKey)
        defer { try? throwaway.store.delete() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainAPIKeyStore.service,
            kSecAttrAccount as String: KeychainAPIKeyStore.account,
            kSecMatchSearchList as String: [throwaway.keychain],
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrLabel as String] as? String == "AI Mission Control supervisor API key")
        #expect(attributes[kSecAttrSynchronizable as String] as? Bool != true)
    }
}
