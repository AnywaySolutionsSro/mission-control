import SwiftUI

/// One page of the Settings window.
public enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general, agents, security, terminal, notifications, projects, supervisor, updates

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .agents: "Agents"
        case .security: "Security"
        case .terminal: "Terminal"
        case .notifications: "Notifications"
        case .projects: "Projects"
        case .supervisor: "Supervisor"
        case .updates: "Updates"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .agents: "cpu"
        case .security: "lock.shield"
        case .terminal: "terminal"
        case .notifications: "bell.badge"
        case .projects: "folder"
        case .supervisor: "sparkles"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }

}

/// The Settings window (⌘,): a flat sidebar of sections and the selected page, in the
/// main window's look.
public struct SettingsView: View {
    static let size = CGSize(width: 820, height: 580)

    let shell: AppShell
    @State private var section: SettingsSection

    public init(shell: AppShell, section: SettingsSection = .general) {
        self.shell = shell
        _section = State(initialValue: section)
    }

    public var body: some View {
        // Behind the same lock as the main window: while locked, nothing here can be read
        // or changed (the app's key, the pinned host key, the lock itself).
        if shell.lock.isLocked {
            LockScreen(lock: shell.lock)
                .frame(width: Self.size.width, height: Self.size.height)
        } else {
            settings
        }
    }

    @ViewBuilder private var settings: some View {
        // Every page shows on both Macs: a laptop manages the Studio's project sources too.
        let sections = SettingsSection.allCases
        let shown = section
        HStack(spacing: 0) {
            SettingsSidebar(sections: sections, selection: $section, shown: shown, version: shell.versionLabel)
                .padding(Metrics.windowInset)
            ScrollView {
                page(shown)
                    .padding(.horizontal, Metrics.xxl)
                    .padding(.top, Metrics.xxl + Metrics.xs)
                    .padding(.bottom, Metrics.xxl)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollIndicators(.automatic)
        }
        .overlay { signIn }
        // Settings is its own window: an Undo toast for a change made here shows here too.
        .overlay(alignment: .bottom) { ToastView(model: shell.model) }
        .frame(width: Self.size.width, height: Self.size.height)
        .background { Backdrop(isWaiting: false) }
        .onChange(of: shell.model.projectSources.pendingOpen, initial: true, openRequested)
    }

    /// "Add project…" or "N suggestions" elsewhere in the app opens Projects with the add flow.
    func openRequested() {
        if shell.model.projectSources.consumeOpenRequest() {
            section = .projects
        }
    }

    /// The sign-in Settings → Agents started.
    @ViewBuilder private var signIn: some View {
        if let flow = shell.model.agents.login, flow.origin == .settings {
            SignInSheet(model: shell.model, flow: flow, terminalHost: shell.terminalHost)
        }
    }

    @ViewBuilder private func page(_ section: SettingsSection) -> some View {
        switch section {
        case .general: GeneralSettingsPage(shell: shell, settings: shell.settings)
        case .agents: AgentSettingsPage(model: shell.model)
        case .security: SecuritySettingsPage(shell: shell)
        case .terminal: TerminalSettingsPage(settings: shell.settings)
        case .notifications: NotificationSettingsPage(settings: shell.settings, host: shell.hostSettings)
        case .projects: ProjectSettingsPage(host: shell.hostSettings, model: shell.model)
        case .supervisor:
            SupervisorSettingsPage(
                host: shell.hostSettings, key: shell.supervisorKey, budget: shell.model.supervisorBudget,
                model: shell.model, notices: shell.settings.suggestions)
        case .updates: UpdateSettingsPage(settings: shell.settings)
        }
    }
}

/// The sections, as the main window's sidebar lists its areas.
struct SettingsSidebar: View {
    let sections: [SettingsSection]
    @Binding var selection: SettingsSection
    let shown: SettingsSection
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                BrandMark()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(Palette.accent)
                Text("Settings")
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
            }
            .padding(.horizontal, Metrics.md)
            .padding(.top, Metrics.xxl + Metrics.sm)
            .padding(.bottom, Metrics.xl)
            ForEach(sections) { section in
                SettingsSidebarItem(section: section, selection: $selection, isSelected: section == shown)
            }
            Spacer(minLength: Metrics.md)
            Text(verbatim: version)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .padding(.horizontal, Metrics.md)
                .padding(.bottom, Metrics.xs)
        }
        .padding(Metrics.md)
        .frame(width: 204)
        .frame(maxHeight: .infinity)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous), fill: Layers.rail)
    }
}

struct SettingsSidebarItem: View {
    let section: SettingsSection
    @Binding var selection: SettingsSection
    let isSelected: Bool

    var body: some View {
        Button(action: select) {
            HStack(spacing: Metrics.md) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
                Text(verbatim: section.title)
                    .font(isSelected ? Typography.bodyEmphasis : Typography.body)
                    .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
                Spacer()
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func select() {
        selection = section
    }
}

// MARK: - Building blocks

/// A page's title and one line about it.
struct SettingsHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(verbatim: title)
                .font(Typography.display)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: subtitle)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
        }
        .padding(.bottom, Metrics.xs)
    }
}

/// A labelled group of settings on a raised, softly stroked surface.
struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: title)
                .padding(.leading, Metrics.xs)
            VStack(alignment: .leading, spacing: Metrics.lg) {
                content
            }
            .padding(Metrics.lg + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface.opacity(0.7), in: shape)
            .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        }
    }
}

/// A setting: its name and a line of explanation on the left, its control on the right.
struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.lg) {
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: detail)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            control
                .fixedSize()
        }
    }
}

/// A one-line note with an icon, tinted by tone.
struct SettingsNote: View {
    let symbol: String
    let text: String
    var color: Color = Palette.textSecondary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: text)
                .font(Typography.small)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color)
    }
}

/// The app's switch: the system toggle in the accent colour.
struct SettingsSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(Palette.accent)
    }
}
