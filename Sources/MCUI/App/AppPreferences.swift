import AppKit
import Foundation

/// The app's light or dark look: following macOS, or fixed.
public enum AppearanceChoice: String, CaseIterable, Identifiable, Sendable {
    case system, dark, light

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    public var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .dark: "moon.fill"
        case .light: "sun.max.fill"
        }
    }

    /// What `NSApp.appearance` is set to: nil follows macOS. Every window, the menu bar
    /// extra and SwiftUI's colour scheme (and so the terminal's theme) follow it.
    @MainActor public var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }
}

/// The user's app preferences in `UserDefaults`. Values are validated on load; anything
/// unknown or out of range reads as the default.
public struct AppPreferences: @unchecked Sendable {
    static let appearanceKey = "MissionControl.appearance"
    static let notificationsKey = "MissionControl.showsNotifications"
    static let fontFamilyKey = "MissionControl.terminalFontFamily"
    static let fontSizeKey = "MissionControl.terminalFontSize"
    static let toolStepsKey = "MissionControl.toolSteps"
    static let supervisorGoalsHiddenKey = "MissionControl.supervisorGoalsHidden"
    static let sessionInspectorShownKey = "MissionControl.sessionInspectorShown"
    /// Also a launch argument: `-MissionControl.performanceDiagnostics YES` (UserDefaults reads
    /// its arguments domain first).
    public static let performanceDiagnosticsKey = "MissionControl.performanceDiagnostics"

    // UserDefaults is documented thread-safe.
    let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var appearance: AppearanceChoice {
        get { defaults.string(forKey: Self.appearanceKey).flatMap(AppearanceChoice.init(rawValue:)) ?? .system }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.appearanceKey) }
    }

    /// macOS notifications for decisions waiting on you; on unless turned off.
    public var showsNotifications: Bool {
        get { defaults.object(forKey: Self.notificationsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.notificationsKey) }
    }

    /// How the conversation shows runs of tool calls; collapsed unless changed.
    public var toolSteps: ToolStepsChoice {
        get { defaults.string(forKey: Self.toolStepsKey).flatMap(ToolStepsChoice.init(rawValue:)) ?? .collapsed }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.toolStepsKey) }
    }

    /// The Supervisor page's goals column hidden on a wide window; shown unless hidden.
    public var supervisorGoalsHidden: Bool {
        get { defaults.object(forKey: Self.supervisorGoalsHiddenKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.supervisorGoalsHiddenKey) }
    }

    /// The session inspector's column on a wide window (SES1); shown unless hidden.
    public var sessionInspectorShown: Bool {
        get { defaults.object(forKey: Self.sessionInspectorShownKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.sessionInspectorShownKey) }
    }

    /// Performance diagnostics (`PerfDiagnostics`); off unless turned on.
    public var performanceDiagnostics: Bool {
        get { defaults.bool(forKey: Self.performanceDiagnosticsKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.performanceDiagnosticsKey) }
    }

    public var terminalFont: TerminalFont {
        get {
            let family = defaults.string(forKey: Self.fontFamilyKey) ?? TerminalFont.defaultFamily
            let size = (defaults.object(forKey: Self.fontSizeKey) as? Double).map { CGFloat($0) }
            return TerminalFont(family: family, size: size ?? TerminalFont.defaultSize)
        }
        nonmutating set {
            defaults.set(newValue.family, forKey: Self.fontFamilyKey)
            defaults.set(Double(newValue.size), forKey: Self.fontSizeKey)
        }
    }
}
