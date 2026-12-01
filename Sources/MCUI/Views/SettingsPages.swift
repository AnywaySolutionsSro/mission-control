import MCProtocol
import SwiftUI

// MARK: - General

/// Appearance and this Mac's role.
struct GeneralSettingsPage: View {
    let shell: AppShell
    @Bindable var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "General", subtitle: "How Octopod looks, and what this Mac does.")
            SettingsCard(title: "Appearance") {
                SettingsRow(title: "Theme", detail: "Follow macOS, or keep every window dark or light.") {
                    AppearancePicker(selection: $settings.appearance)
                }
                SettingsRow(
                    title: "Tool steps",
                    detail: "Fold each run of commands and file reads into one line you can open."
                ) {
                    ToolStepsPicker(selection: $settings.toolSteps)
                }
            }
            SettingsCard(title: "Role") {
                RoleSummary(shell: shell)
            }
            if let resilience = shell.resilience {
                StudioCard(resilience: resilience)
                ReadinessCard(resilience: resilience)
            }
            SettingsCard(title: "Troubleshooting") {
                SettingsRow(
                    title: "Performance diagnostics",
                    detail: "Write a summary of what the window does, once a second, to client-perf.log."
                ) {
                    SettingsSwitch(isOn: $settings.performanceDiagnostics)
                }
                if let path = shell.diagnosticsLog.displayPath {
                    DiagnosticsLogRow(path: path, log: shell.diagnosticsLog)
                }
            }
        }
    }
}

/// Where the diagnostics log is (`DiagnosticsLog`), with **Show in Finder**.
struct DiagnosticsLogRow: View {
    let path: String
    let log: DiagnosticsLog

    var body: some View {
        HStack(spacing: Metrics.md) {
            Text(verbatim: path)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: Metrics.md)
            Button(action: reveal) {
                PillLabel(title: "Show in Finder", symbol: "folder", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
        }
    }

    func reveal() {
        log.reveal()
    }
}

/// System, Dark and Light as one segmented pill.
struct AppearancePicker: View {
    @Binding var selection: AppearanceChoice

    var body: some View {
        ChoicePicker(selection: $selection, title: \.title, symbol: \.symbol)
    }
}

/// Collapsed and Expanded tool steps as one segmented pill.
struct ToolStepsPicker: View {
    @Binding var selection: ToolStepsChoice

    var body: some View {
        ChoicePicker(selection: $selection, title: \.title, symbol: \.symbol)
    }
}

/// A few choices as one segmented pill: each its symbol and title.
struct ChoicePicker<Choice: CaseIterable & Identifiable & Hashable>: View where Choice.AllCases: RandomAccessCollection {
    @Binding var selection: Choice
    let title: KeyPath<Choice, String>
    let symbol: KeyPath<Choice, String>

    var body: some View {
        HStack(spacing: Metrics.xxs) {
            ForEach(Choice.allCases) { choice in
                ChoiceOption(
                    title: choice[keyPath: title], symbol: choice[keyPath: symbol],
                    choice: choice, selection: $selection)
            }
        }
        .padding(3)
        .background(Palette.well, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

/// One choice of a `ChoicePicker`.
struct ChoiceOption<Choice: Hashable>: View {
    let title: String
    let symbol: String
    let choice: Choice
    @Binding var selection: Choice

    private var isSelected: Bool { selection == choice }

    var body: some View {
        Button(action: select) {
            HStack(spacing: Metrics.xs + 2) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(verbatim: title)
            }
            .font(isSelected ? Typography.bodyEmphasis : Typography.body)
            .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
            .padding(.horizontal, Metrics.md)
            .frame(height: Metrics.controlHeight - 2)
            .background(isSelected ? Palette.accentSoft : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    func select() {
        selection = choice
    }
}

/// The current role, as the role picker words it, and the way back to the picker.
struct RoleSummary: View {
    let shell: AppShell

    var body: some View {
        let choice = Self.choice(for: shell.role)
        HStack(alignment: .center, spacing: Metrics.md) {
            Image(systemName: choice?.symbol ?? "questionmark.circle")
                .font(.system(size: 20))
                .foregroundStyle(Palette.accent)
                .frame(width: 40, height: 40)
                .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: choice?.title ?? "No role chosen yet")
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.detail(role: shell.role, studio: shell.terminalHost))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: changeRole) {
                PillLabel(title: "Change Role…", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(shell.role == nil)
        }
    }

    /// The picker's tile for `role` (headless `host` reads as the Studio).
    static func choice(for role: AppRole?) -> RoleOption.Choice? {
        guard let role else { return nil }
        let shown: AppRole = role.runsHost ? .both : .client
        return RoleOption.Choice.all.first { $0.role == shown }
    }

    static func detail(role: AppRole?, studio: HostAddress?) -> String {
        switch role {
        case nil: "Pick one in the main window."
        case .client: "Connected over ssh to " + (studio?.value ?? "your Studio") + "."
        case .host, .both: "Sessions, approvals and phone pushes run on this Mac."
        }
    }

    /// Stops the role and brings up the picker in the main window (as the app menu does).
    func changeRole() {
        shell.changeRole()
        shell.openWindow()
    }
}

// MARK: - Terminal

/// The live terminal's font family and size, applied to open terminals at once.
struct TerminalSettingsPage: View {
    @Bindable var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Terminal", subtitle: "The typeface of the live session view.")
            SettingsCard(title: "Font") {
                FontFamilyList(settings: settings)
                if !settings.isFontFamilyInstalled {
                    SettingsNote(
                        symbol: "exclamationmark.triangle.fill",
                        text: "\(settings.terminalFont.family) isn’t installed on this Mac, so SF Mono is used.",
                        color: Palette.warning
                    )
                }
                SettingsRow(title: "Size", detail: "From 9 to 24 points.") {
                    HStack(spacing: Metrics.md) {
                        Slider(value: $settings.fontSize, in: Double(TerminalFont.sizes.lowerBound)...Double(TerminalFont.sizes.upperBound), step: 1)
                            .frame(width: 180)
                            .tint(Palette.accent)
                        Text(verbatim: "\(Int(settings.terminalFont.size)) pt")
                            .font(Typography.numeric)
                            .foregroundStyle(Palette.textPrimary)
                            .frame(width: 40, alignment: .trailing)
                        Stepper("", value: $settings.fontSize, in: Double(TerminalFont.sizes.lowerBound)...Double(TerminalFont.sizes.upperBound), step: 1)
                            .labelsHidden()
                    }
                }
            }
            SettingsCard(title: "Preview") {
                TerminalFontPreview(font: settings.terminalFont)
            }
        }
    }
}

/// Installed fixed-pitch families, each shown in its own face.
struct FontFamilyList: View {
    let settings: AppSettings

    private var well: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.wellRadius + 2, style: .continuous)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Metrics.xxs) {
                    ForEach(settings.offeredFontFamilies, id: \.self) { family in
                        FontFamilyRow(settings: settings, family: family, isSelected: family == settings.terminalFont.family)
                            .id(family)
                    }
                }
                .padding(Metrics.xs)
            }
            .frame(height: 168)
            .background(Palette.well, in: well)
            .overlay(well.strokeBorder(Palette.stroke, lineWidth: 1))
            .onAppear { proxy.scrollTo(settings.terminalFont.family, anchor: .center) }
        }
    }
}

struct FontFamilyRow: View {
    let settings: AppSettings
    let family: String
    let isSelected: Bool

    var body: some View {
        Button(action: select) {
            HStack {
                Text(verbatim: family)
                    .font(Font(TerminalFont(family: family, size: 13).resolve()))
                    .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Palette.accent)
                }
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 28)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius - 2, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func select() {
        settings.setFontFamily(family)
    }
}

/// A few lines of a session, in the terminal's own colours and the chosen font.
struct TerminalFontPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    let font: TerminalFont

    var body: some View {
        let theme = TerminalTheme.forScheme(colorScheme)
        let foreground = Color(nsColor: theme.foreground)
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "~/code/atelier $ npm test -- --watch=false")
                .foregroundStyle(foreground)
            Text(verbatim: "✓ 128 passed · 0 failed · 4.2 s")
                .foregroundStyle(Palette.success)
            HStack(spacing: 0) {
                Text(verbatim: "~/code/atelier $ ").foregroundStyle(foreground)
                Rectangle()
                    .fill(Color(nsColor: theme.caret))
                    .frame(width: font.size * 0.6, height: font.size * 1.2)
            }
        }
        .font(Font(font.resolve()))
        .lineLimit(1)
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: theme.background), in: RoundedRectangle(cornerRadius: Metrics.wellRadius + 2, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.wellRadius + 2, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: 1)
        )
    }
}

// MARK: - Updates

/// Sparkle's daily check and a manual check; both off in builds that do not update.
struct UpdateSettingsPage: View {
    @Bindable var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Updates", subtitle: "Signed releases, from Octopod’s own feed.")
            SettingsCard(title: "Software update") {
                SettingsRow(
                    title: "Check for updates automatically",
                    detail: "Once a day. You’re always asked before anything installs."
                ) {
                    SettingsSwitch(isOn: $settings.checksForUpdatesAutomatically)
                        .disabled(!settings.updatesAvailable)
                }
                Divider().overlay(Palette.stroke)
                SettingsRow(title: "Check now", detail: "Looks for a newer release straight away.") {
                    Button(action: settings.checkForUpdates) {
                        PillLabel(title: "Check Now", symbol: "arrow.clockwise", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .outline))
                    .disabled(!settings.canCheckForUpdates)
                }
                if !settings.updatesAvailable {
                    SettingsNote(
                        symbol: "info.circle.fill",
                        text: "Updates are off in this build. Development builds never update themselves; install a release to get updates."
                    )
                }
            }
        }
    }
}
