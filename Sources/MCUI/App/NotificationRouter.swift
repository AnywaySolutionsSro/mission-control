import Foundation
import MCProtocol
import UserNotifications

/// The parts of `UNUserNotificationCenter` the router uses, so tests can record them.
/// `UNUserNotificationCenter` conforms with its own methods.
@MainActor
public protocol UserNotificationCentering: AnyObject {
    var delegate: (any UNUserNotificationCenterDelegate)? { get set }
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func add(_ request: UNNotificationRequest) async throws
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: UserNotificationCentering {}

/// Turns new decisions into macOS notifications, and their actions into verdicts.
///
/// A notification carries the sanitized headline only. Approve is offered only when the
/// whole command fits and nothing in it was hidden (the menu bar's rule); otherwise the
/// only action is Open. Nothing is posted while the app is frontmost with the inbox shown.
@MainActor
public final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    public static let decisionCategory = "DECISION"
    public static let reviewCategory = "DECISION_REVIEW"
    public static let approveAction = "APPROVE"
    public static let denyAction = "DENY"
    public static let openAction = "OPEN"
    static let title = "Octopod"
    static let thread = "decisions"

    let center: (any UserNotificationCentering)?
    let model: AppModel
    private let isAppActive: @MainActor () -> Bool
    let onOpen: @MainActor () -> Void
    private let isEnabled: @MainActor () -> Bool
    /// Whether the user wants notifications of this kind (Settings → Notifications).
    let kindEnabled: @MainActor (AttentionKind) -> Bool
    /// At most one notification per session and kind every two minutes (not approvals).
    var coalescer = AttentionCoalescer()
    let log: @MainActor (String) -> Void
    /// Urgent suggestions' switch and ledger (Settings › Supervisor); the shell gives the
    /// stored one, so their limits hold across launches.
    public var suggestionNotices = SuggestionNoticeSettings(preferences: nil)
    /// Where a notification's logo is written before the system takes it.
    var logoDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("Octopod-notification-logos")

    /// `center` is nil where notifications are unavailable (an unbundled executable).
    public init(
        center: (any UserNotificationCentering)?,
        model: AppModel,
        isAppActive: @escaping @MainActor () -> Bool,
        onOpen: @escaping @MainActor () -> Void,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        kindEnabled: @escaping @MainActor (AttentionKind) -> Bool = { _ in true },
        log: @escaping @MainActor (String) -> Void = AppLog.notice
    ) {
        self.isEnabled = isEnabled
        self.kindEnabled = kindEnabled
        self.center = center
        self.model = model
        self.isAppActive = isAppActive
        self.onOpen = onOpen
        self.log = log
    }

    static let categories: Set<UNNotificationCategory> = [
        UNNotificationCategory(
            identifier: decisionCategory,
            actions: [
                UNNotificationAction(identifier: approveAction, title: "Approve", options: [.authenticationRequired]),
                UNNotificationAction(identifier: denyAction, title: "Deny", options: [.destructive]),
            ],
            intentIdentifiers: []
        ),
        UNNotificationCategory(
            identifier: reviewCategory,
            actions: [UNNotificationAction(identifier: openAction, title: "Open", options: [.foreground])],
            intentIdentifiers: []
        ),
        attentionCategoryDefinition,
    ]

    /// Becomes the center's delegate, registers the categories and asks for permission.
    public func activate() async {
        guard let center else { return }
        center.delegate = self
        center.setNotificationCategories(Self.categories)
        observeAttention()
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            log("notifications: authorization failed")
        }
    }

    /// False when the user turned notifications off in Settings, or is already looking at
    /// the inbox.
    public var shouldPost: Bool {
        isEnabled() && !(isAppActive() && model.selection.area == .inbox)
    }

    /// Called for every message from the host, after the model has applied it.
    public func handle(_ message: ServerMessage) async {
        if case .housekeepingResult(let result) = message {
            await postAutomaticCleanup(result)
        }
        if case .suggestions(let items, _, _) = message {
            await postUrgentSuggestions(items)
        }
        guard let center, case .event(_, let event) = message else { return }
        switch event {
        case .decisionCreated(let record) where shouldPost && kindEnabled(.approval):
            do {
                try await center.add(withLogo(Self.request(for: record), sessionId: record.sessionId))
            } catch {
                log("notifications: posting failed")
            }
        case .decisionResolved(let record):
            center.removeDeliveredNotifications(withIdentifiers: [record.id.uuidString])
        case .clientConnected(let device) where isEnabled():
            // Posted whatever area is selected. (Frontmost with the inbox shown, the banner is
            // held back like any other and the in-app toast says the same.)
            do {
                try await center.add(Self.request(for: device))
            } catch {
                log("notifications: posting failed")
            }
        default:
            break
        }
    }

    static func request(for record: DecisionRecord) -> UNNotificationRequest {
        let headline = SanitizedDecision(record).headline
        let command = approvableCommand(record)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = command.map { headline + "\n" + $0 } ?? headline
        content.threadIdentifier = thread
        content.categoryIdentifier = command == nil ? reviewCategory : decisionCategory
        content.sound = .default
        return UNNotificationRequest(identifier: record.id.uuidString, content: content, trigger: nil)
    }

    static let devicesThread = "devices"
    static let housekeepingThread = "housekeeping"
    static let suggestionsThread = "suggestions"
    static let suggestionPrefix = "suggestion."

    /// Only urgent suggestions notify (a security macOS update, the disk under half the
    /// low-disk threshold): at most once per item and once per kind a day, and never while
    /// notifications or this kind of them are off (`SuggestionNoticeSettings`).
    func postUrgentSuggestions(_ items: [Suggestion]) async {
        guard let center, isEnabled() else { return }
        for item in suggestionNotices.admit(items) {
            do {
                try await center.add(Self.request(for: item))
            } catch {
                log("notifications: posting failed")
            }
        }
    }

    static func request(for item: Suggestion) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = CardText.plain(item.title, maxLength: AppModel.Limits.headline)
        content.threadIdentifier = suggestionsThread
        content.categoryIdentifier = reviewCategory
        content.sound = .default
        return UNNotificationRequest(identifier: suggestionPrefix + item.id, content: content, trigger: nil)
    }

    /// A scheduled run that removed something is told, quietly: its one-line summary as a
    /// passive notification, with no sound and nothing to answer. A run that removed
    /// nothing, and a clean-up the user clicked, are not.
    func postAutomaticCleanup(_ result: HousekeepingResult) async {
        guard let center, result.automatic, isEnabled(), let body = HousekeepingSummary.sentence(result) else { return }
        let content = UNMutableNotificationContent()
        content.title = Self.title
        content.body = body
        content.threadIdentifier = Self.housekeepingThread
        content.interruptionLevel = .passive
        do {
            try await center.add(UNNotificationRequest(identifier: "housekeeping", content: content, trigger: nil))
        } catch {
            log("notifications: posting failed")
        }
    }

    static func request(for device: ClientDevice) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = AppModel.newDeviceMessage(device)
        content.threadIdentifier = devicesThread
        content.sound = .default
        return UNNotificationRequest(identifier: "device-" + device.id, content: content, trigger: nil)
    }

    /// The command to show in full on the body's second line when Approve may be offered;
    /// nil means Open only. Only a Bash command qualifies, and only when it reads exactly as
    /// it will run: no hidden characters, short enough never to be cut, and unchanged by
    /// sanitizing. Other tools (MCP, Write, Edit, …) carry input the notification cannot
    /// show, so they are always reviewed in the window. So is a command with notes (in the
    /// background, a timeout, the sandbox off): the notification does not show them.
    static func approvableCommand(_ record: DecisionRecord) -> String? {
        guard record.toolName == "Bash", !record.detailTruncated, record.notes.isEmpty else { return nil }
        let revealed = CardText.reveal(record.detail, maxLength: AppModel.Limits.inlineDetail)
        let line = CardText.plain(record.detail, maxLength: AppModel.Limits.inlineDetail)
        guard !record.detail.isEmpty, !revealed.hadHiddenCharacters, !revealed.truncated,
              revealed.text == record.detail, line == record.detail
        else { return nil }
        return line
    }

    /// Approve and Deny become `.decide` through the model (one verdict per decision, only
    /// while connected). When that is not possible, or for Open and a click on the
    /// notification, the window opens on the card instead.
    public func respond(action: String, identifier: String) {
        if let attentionId = Self.attentionId(identifier) {
            openAttention(attentionId, action: action)
            return
        }
        if identifier.hasPrefix(Self.suggestionPrefix) {
            guard action != UNNotificationDismissActionIdentifier else { return }
            model.showSuggestion(String(identifier.dropFirst(Self.suggestionPrefix.count)))
            onOpen()
            return
        }
        guard action != UNNotificationDismissActionIdentifier, let id = UUID(uuidString: identifier) else { return }
        let record = model.canDecide ? model.pending.first(where: { $0.id == id }) : nil
        if let record, action == Self.approveAction, Self.approvableCommand(record) != nil {
            model.decide(id: id, verdict: .allow)
        } else if record != nil, action == Self.denyAction {
            model.decide(id: id, verdict: .deny)
        } else {
            model.show(.inbox)
            model.select(decision: id)
            onOpen()
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let identifier = response.notification.request.identifier
        await respond(action: action, identifier: identifier)
    }

    /// While the app is frontmost, a notification still shows unless the inbox is visible.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await shouldPost ? [.banner, .list, .sound] : []
    }
}
