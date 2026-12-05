import Foundation
import MCProtocol
import UserNotifications

/// Notifications for every kind of attention other than approvals (which keep their own
/// path, with Approve and Deny). Each carries the kind as its title and our own one-line
/// reason; clicking it opens the item.
extension NotificationRouter {
    public static let attentionCategory = "ATTENTION"
    static let attentionPrefix = "attention."
    static let attentionThread = "attention"

    static var attentionCategoryDefinition: UNNotificationCategory {
        UNNotificationCategory(
            identifier: attentionCategory,
            actions: [UNNotificationAction(identifier: openAction, title: "Open", options: [.foreground])],
            intentIdentifiers: []
        )
    }

    /// Posts and withdraws as the model's queue changes.
    func observeAttention() {
        model.attention.onChange = { [weak self] arrived, departed in
            Task { await self?.attentionChanged(arrived: arrived, departed: departed) }
        }
    }

    /// Posts each new item the user wants to hear about (one per session and kind every
    /// two minutes) and removes the notifications of items that left the queue.
    func attentionChanged(arrived: [AttentionItem], departed: [String]) async {
        guard let center else { return }
        let gone = departed.filter { !$0.hasPrefix(AttentionKind.approval.rawValue + ":") }
        if !gone.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: gone.map { Self.attentionPrefix + $0 })
        }
        for item in arrived where item.kind != .approval && shouldPost && kindEnabled(item.kind) {
            guard coalescer.admit(sessionId: item.sessionId, kind: item.kind, at: item.raisedAt) else { continue }
            do {
                try await center.add(withLogo(Self.request(for: item), sessionId: item.sessionId))
            } catch {
                log("notifications: posting failed")
            }
        }
    }

    static func request(for item: AttentionItem) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = item.kind.title
        content.body = item.projectName + " · " + item.sessionName + "\n" + item.reason
        content.threadIdentifier = attentionThread
        content.categoryIdentifier = attentionCategory
        content.sound = .default
        return UNNotificationRequest(identifier: attentionPrefix + item.id, content: content, trigger: nil)
    }

    /// The queue item a notification stands for, or nil for a decision's notification.
    static func attentionId(_ identifier: String) -> String? {
        guard identifier.hasPrefix(attentionPrefix) else { return nil }
        return String(identifier.dropFirst(attentionPrefix.count))
    }

    /// A click (or Open) shows the item; dismissing the notification does nothing.
    func openAttention(_ id: String, action: String) {
        guard action != UNNotificationDismissActionIdentifier else { return }
        model.openAttention(id: id)
        onOpen()
    }
}
