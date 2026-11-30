import CryptoKit
import Foundation
import MCProtocol

/// Who is on the other end of a control connection, for `PresenceGate`.
public enum ConnectionPresence: Equatable, Sendable {
    /// No relay hello: a process of this user on the Studio (its own window, or anything
    /// else running as the user, which the account boundary covers: SECURITY.md).
    case local
    /// A laptop through `mc-relay`; `key` is the presence key its `authorized_keys` line
    /// names (raw P-256), nil for a line made before presence keys existed.
    case remote(key: Data?)
}

/// The host-side check of `PresenceProof` (W4-SEC2, R1 cross-cutting).
///
/// From a remote connection, a sensitive request is applied only with a proof that
/// verifies against that connection's enrolled key, was made within `maxAge` (and not more
/// than `maxSkew` in the future), and was never seen before. A remote connection without an
/// enrolled key cannot make sensitive requests at all.
///
/// "Never seen before" holds across host restarts when the gate has a `ledger` (the store's
/// `spent_presence`, `Store.spendPresence`): a proof is accepted only once the ledger has
/// recorded it, and one the ledger cannot record is refused.
struct PresenceGate {
    /// Records a used proof by the message it signed and when; false when it was used
    /// before, or too many are kept. Throws when it cannot record it.
    typealias Ledger = @Sendable (_ message: Data, _ signedAt: Date, _ now: Date) throws -> Bool
    static let maxAge: TimeInterval = 120
    static let maxSkew: TimeInterval = 30
    /// Proofs remembered against replay (they expire with `maxAge` anyway).
    static let maxSpent = 1_024

    enum Refusal: Error, Equatable {
        case notEnrolled, missing, stale, invalid, replayed, unrecorded

        var message: String {
            switch self {
            case .notEnrolled:
                "Not done: this laptop has no approval key on the Studio. Set up access again in Settings › Security."
            case .missing: "Not done: confirm it with Touch ID on the laptop."
            case .stale: "Not done: the confirmation expired. Try again."
            case .invalid: "Not done: the confirmation did not match this request."
            case .replayed: "Not done: that confirmation was already used."
            case .unrecorded: "Not done: the Studio could not record the confirmation. Try again."
            }
        }
    }

    private var spent: [Data: Date] = [:]
    /// Where used proofs are kept across restarts; nil: in memory only.
    let ledger: Ledger?

    init(ledger: Ledger? = nil) {
        self.ledger = ledger
    }

    /// The gate of a host whose used proofs the store keeps (`Store.spendPresence`).
    static func kept(in store: Store) -> PresenceGate {
        PresenceGate { message, signedAt, now in
            try store.spendPresence(
                message, signedAt: signedAt, forgetBefore: now.addingTimeInterval(-(maxAge + maxSkew)), limit: maxSpent)
        }
    }

    /// `use` names what the proof is spent on when one proof covers several requests (a batch's
    /// rows): it is spent once per use, never twice for the same one.
    mutating func check(
        _ proof: PresenceProof?, for statement: PresenceStatement, from connection: ConnectionPresence, now: Date,
        use: String? = nil
    ) -> Refusal? {
        guard case .remote(let enrolled) = connection else { return nil }
        // x963 checks the point is on the curve (the raw form does not).
        guard let enrolled, let key = try? P256.Signing.PublicKey(x963Representation: Data([4]) + enrolled) else {
            return .notEnrolled
        }
        guard let proof else { return .missing }
        let age = now.timeIntervalSince(proof.signedAt)
        guard age <= Self.maxAge, age >= -Self.maxSkew else { return .stale }
        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature),
              key.isValidSignature(signature, for: statement.message(signedAt: proof.signedAt))
        else { return .invalid }
        // Keyed by what was signed, not by the signature: an ECDSA signature can be
        // rewritten into a second valid one for the same message.
        let message = statement.message(signedAt: proof.signedAt) + Data((use.map { "#" + $0 } ?? "").utf8)
        spent = spent.filter { now.timeIntervalSince($0.value) <= Self.maxAge + Self.maxSkew }
        guard spent[message] == nil, spent.count < Self.maxSpent else { return .replayed }
        if let ledger {
            do {
                guard try ledger(message, proof.signedAt, now) else { return .replayed }
            } catch {
                return .unrecorded
            }
        }
        spent[message] = proof.signedAt
        return nil
    }
}
