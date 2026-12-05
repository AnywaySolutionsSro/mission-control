import Foundation
import MCHost
import Observation

/// The supervisor's API key in Settings (only where this Mac runs the host). The key goes
/// straight from the field to the Keychain: the field is cleared once it is stored, and
/// afterwards only its last four characters are shown. It never crosses the control socket.
@MainActor
@Observable
public final class SupervisorKeySettings {
    public static let consoleURL = "https://console.anthropic.com/settings/limits"

    /// What is typed in the secure field; emptied as soon as the key is stored.
    public var input = ""
    /// The stored key's last four characters, or nil when no key is stored.
    public private(set) var hint: String?
    /// Why the last save or removal failed, in a line.
    public private(set) var problem: String?
    /// True while Remove asks for confirmation.
    public var confirmingRemoval = false
    @ObservationIgnored private let store: any APIKeyStoring
    @ObservationIgnored private let onChange: @MainActor () -> Void

    /// `onChange` runs after a key was stored or removed.
    public init(store: any APIKeyStoring, onChange: @escaping @MainActor () -> Void = {}) {
        self.store = store
        self.onChange = onChange
    }

    /// Reads whether a key is stored (and its last four characters).
    public func load() {
        hint = store.keyHint()
    }

    public var canSave: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Stores the typed key, then clears the field. An invalid key is never stored.
    public func save() {
        guard canSave else { return }
        do {
            try store.store(input)
            input = ""
            problem = nil
            hint = store.keyHint()
            onChange()
        } catch {
            problem = Self.message(error)
        }
    }

    public func askToRemove() {
        confirmingRemoval = true
    }

    public func cancelRemoval() {
        confirmingRemoval = false
    }

    /// Deletes the stored key (after the confirmation).
    public func remove() {
        confirmingRemoval = false
        do {
            try store.delete()
            problem = nil
            hint = nil
            onChange()
        } catch {
            problem = Self.message(error)
        }
    }

    /// Never includes the key itself.
    static func message(_ error: APIKeyStoreError) -> String {
        switch error {
        case .invalidKey:
            "That isn’t an Anthropic API key: it starts with “\(AnthropicAPIKey.prefix)” and has no spaces."
        case .keychain(let status):
            "The Keychain refused (error \(status)). Nothing was changed."
        }
    }
}
