import AppKit
import Foundation
import MCUpdate
import Observation

/// The Settings window's app-wide choices. Each change is saved at once and takes effect
/// at once: the appearance on every window, notifications on the next decision, the font
/// on open terminals, the update schedule in Sparkle.
@MainActor
@Observable
public final class AppSettings {
    public var appearance: AppearanceChoice {
        didSet {
            preferences.appearance = appearance
            applyAppearance(appearance)
        }
    }

    public var showsNotifications: Bool {
        didSet { preferences.showsNotifications = showsNotifications }
    }

    /// Which kinds of attention notify, and when a session counts as stuck.
    public let attention: AttentionSettings

    /// Whether urgent suggestions notify, and which already did (Settings › Supervisor).
    public let suggestions: SuggestionNoticeSettings

    /// Tool strips folded to one line, or every call shown.
    public var toolSteps: ToolStepsChoice {
        didSet {
            preferences.toolSteps = toolSteps
            onToolStepsChange(toolSteps)
        }
    }

    /// Hands a new tool-steps choice to whatever draws conversations (the shell: its model).
    @ObservationIgnored public var onToolStepsChange: @MainActor (ToolStepsChoice) -> Void = { _ in }

    /// Performance diagnostics: one summary line a second in `client-perf.log` while on.
    public var performanceDiagnostics: Bool {
        didSet {
            preferences.performanceDiagnostics = performanceDiagnostics
            onDiagnosticsChange(performanceDiagnostics)
        }
    }

    /// Hands the diagnostics switch to whatever counts (the shell: its `PerfDiagnostics`).
    @ObservationIgnored public var onDiagnosticsChange: @MainActor (Bool) -> Void = { _ in }

    public var terminalFont: TerminalFont {
        didSet { preferences.terminalFont = terminalFont }
    }

    /// Mirrors Sparkle's setting (false and unused without an updater).
    public var checksForUpdatesAutomatically: Bool {
        didSet { updater?.automaticallyChecksForUpdates = checksForUpdatesAutomatically }
    }

    /// Installed fixed-pitch families, read when first shown.
    public var fontFamilies: [String] {
        if let cachedFamilies { return cachedFamilies }
        let families = listFontFamilies()
        cachedFamilies = families
        return families
    }

    @ObservationIgnored private var cachedFamilies: [String]?

    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let updater: (any Updater)?
    @ObservationIgnored private let applyAppearance: @MainActor (AppearanceChoice) -> Void
    @ObservationIgnored private let listFontFamilies: @MainActor () -> [String]

    /// Applies the stored appearance straight away.
    public init(
        preferences: AppPreferences,
        updater: (any Updater)?,
        applyAppearance: @escaping @MainActor (AppearanceChoice) -> Void,
        fontFamilies: @escaping @MainActor () -> [String]
    ) {
        self.preferences = preferences
        self.updater = updater
        self.applyAppearance = applyAppearance
        listFontFamilies = fontFamilies
        appearance = preferences.appearance
        showsNotifications = preferences.showsNotifications
        attention = AttentionSettings(preferences: preferences)
        suggestions = SuggestionNoticeSettings(preferences: preferences)
        terminalFont = preferences.terminalFont
        toolSteps = preferences.toolSteps
        performanceDiagnostics = preferences.performanceDiagnostics
        checksForUpdatesAutomatically = updater?.automaticallyChecksForUpdates ?? false
        applyAppearance(appearance)
    }

    // MARK: Terminal

    public func setFontFamily(_ family: String) {
        terminalFont = TerminalFont(family: family, size: terminalFont.size)
    }

    public var fontSize: Double {
        get { Double(terminalFont.size) }
        set { terminalFont = TerminalFont(family: terminalFont.family, size: CGFloat(newValue)) }
    }

    /// The families to offer: the installed ones, plus the chosen one when it is missing
    /// (so the choice stays visible while SF Mono stands in for it).
    public var offeredFontFamilies: [String] {
        fontFamilies.contains(terminalFont.family) ? fontFamilies : [terminalFont.family] + fontFamilies
    }

    public var isFontFamilyInstalled: Bool {
        fontFamilies.contains(terminalFont.family)
    }

    // MARK: Updates

    /// False in development builds, where the updater is off.
    public var updatesAvailable: Bool { updater != nil }

    public var canCheckForUpdates: Bool { updater?.canCheckForUpdates ?? false }

    public func checkForUpdates() {
        updater?.checkForUpdates()
    }
}
