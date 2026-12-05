import Foundation

/// "Approve from phone": the topic the phone's buttons post to, and how long a decision
/// waits for a connected client before the phone is asked.
public struct PhoneApprovalsConfig: Codable, Sendable, Equatable {
    public static let defaultDelaySeconds = 120
    public static let maxDelaySeconds = 3_600

    public var enabled: Bool
    /// A second random topic on the same ntfy server. Treated as public: a reply only
    /// counts when its token verifies (`PhoneTokenSigner`).
    public var replyTopic: String
    /// With a client connected, the phone is asked only after this long unanswered.
    public var delaySeconds: Int

    public init(enabled: Bool, replyTopic: String, delaySeconds: Int = PhoneApprovalsConfig.defaultDelaySeconds) {
        self.enabled = enabled
        self.replyTopic = replyTopic
        self.delaySeconds = delaySeconds
    }

    /// Off, with a fresh random reply topic.
    public static func generate() -> PhoneApprovalsConfig {
        PhoneApprovalsConfig(enabled: false, replyTopic: NtfyConfig.generate().topic)
    }

    public var hasSafeTopic: Bool { NtfyConfig(topic: replyTopic).hasSafeTopic }

    /// `delaySeconds` kept within 0 and `maxDelaySeconds`.
    public var delay: Duration {
        .seconds(min(max(delaySeconds, 0), Self.maxDelaySeconds))
    }
}
