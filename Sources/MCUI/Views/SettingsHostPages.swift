import SwiftUI

// MARK: - Notifications

/// macOS notifications on every Mac; the host's ntfy phone push where it runs.
struct NotificationSettingsPage: View {
    @Bindable var settings: AppSettings
    let host: HostSettings?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Notifications", subtitle: "How you hear that a session is waiting on you.")
            SettingsCard(title: "On this Mac") {
                SettingsRow(
                    title: "Notify me when a session waits",
                    detail: "A macOS notification for each new decision, with Approve and Deny for short commands. Never while the inbox is in front."
                ) {
                    SettingsSwitch(isOn: $settings.showsNotifications)
                }
            }
            AttentionNotificationCard(settings: settings.attention)
                .opacity(settings.showsNotifications ? 1 : 0.55)
            if let host {
                HostSettingsGate(host: host) { draft in
                    NtfyCard(host: host, draft: draft)
                    PhoneApprovalCard(host: host, draft: draft)
                }
            } else {
                SettingsCard(title: "Phone push (ntfy)") {
                    SettingsNote(symbol: "desktopcomputer", text: "Phone pushes are sent by the Studio. Set them up in Settings there.")
                }
            }
        }
    }
}

/// The ntfy switch, server and topic.
struct NtfyCard: View {
    let host: HostSettings
    @Binding var draft: HostSettingsDraft

    var body: some View {
        SettingsCard(title: "Phone push (ntfy)") {
            SettingsRow(
                title: "Push to my phone",
                detail: "A headline-only push through ntfy when something needs you. Subscribe to the topic in the ntfy app."
            ) {
                SettingsSwitch(isOn: $draft.ntfyEnabled)
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                SectionLabel(title: "Server")
                SetupField(placeholder: "https://ntfy.sh", text: $draft.ntfyServer, mono: false)
                SectionLabel(title: "Topic")
                    .padding(.top, Metrics.xs)
                HStack(spacing: Metrics.sm) {
                    SetupField(placeholder: "mc-…", text: $draft.ntfyTopic, mono: true)
                    Button(action: host.generateTopic) {
                        PillLabel(title: "Generate New", symbol: "dice", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
                }
                SettingsNote(symbol: "key.fill", text: "The topic is the only secret: anyone who knows it can read the pushes.")
            }
            .opacity(draft.ntfyEnabled ? 1 : 0.55)
            NtfyKindRows(draft: $draft)
                .opacity(draft.ntfyEnabled ? 1 : 0.55)
        }
    }
}

// MARK: - Projects

/// The folders whose git repositories can start sessions.
struct ProjectSettingsPage: View {
    let host: HostSettings?
    let git: GitPanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Projects", subtitle: "Folders whose git repositories you can start sessions in.")
            if let host {
                HostSettingsGate(host: host) { draft in
                    ProjectRootsCard(host: host, roots: draft.wrappedValue.projectRoots)
                    HousekeepingSettingsCard(draft: draft)
                }
            }
            WorktreeDefaultCard(git: git)
        }
    }
}

/// The one switch of housekeeping: whether the daily scan may clean by itself.
struct HousekeepingSettingsCard: View {
    @Binding var draft: HostSettingsDraft

    var body: some View {
        SettingsCard(title: "Housekeeping") {
            SettingsRow(
                title: "Clean up safe leftovers automatically",
                detail: "Once a day the Studio removes git worktrees that are clean and merged, and build folders of projects idle for a week. Everything else waits for your click on the Dashboard."
            ) {
                SettingsSwitch(isOn: $draft.cleansAutomatically)
            }
            SettingsNote(
                symbol: "hand.raised.fill",
                text: "Never touched: anything with uncommitted work, unmerged commits, a session using it, or outside your projects. Build folders go to the Trash.")
        }
    }
}

struct ProjectRootsCard: View {
    let host: HostSettings
    let roots: [String]
    @State private var picking = false

    var body: some View {
        SettingsCard(title: "Project folders") {
            VStack(spacing: Metrics.xxs) {
                ForEach(roots, id: \.self) { root in
                    ProjectRootRow(host: host, root: root)
                }
                if roots.isEmpty {
                    SettingsNote(symbol: "folder.badge.questionmark", text: "No folders yet: New Session will have no projects to offer.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Metrics.md)
                }
            }
            HStack {
                Text("Each folder’s direct children that are git repositories become projects.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                Spacer(minLength: Metrics.md)
                Button(action: pick) {
                    PillLabel(title: "Add Folder…", symbol: "plus", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], onCompletion: host.addFolder)
    }

    func pick() {
        picking = true
    }
}

struct ProjectRootRow: View {
    let host: HostSettings
    let root: String

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "folder.fill")
                .font(.system(size: 13))
                .foregroundStyle(Palette.accent)
            Text(verbatim: root)
                .font(Typography.mono)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Metrics.md)
            Button(action: remove) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Remove this folder")
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 38)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
    }

    func remove() {
        host.removeRoot(root)
    }
}

// MARK: - Loading and saving

/// The host's settings once its config file loads, with the save bar beneath; otherwise
/// why they are not available yet.
struct HostSettingsGate<Content: View>: View {
    @Bindable var host: HostSettings
    @ViewBuilder let content: (Binding<HostSettingsDraft>) -> Content

    var body: some View {
        Group {
            if let draft = Binding($host.draft) {
                content(draft)
                HostSaveBar(host: host)
            } else {
                SettingsCard(title: "Host") {
                    SettingsNote(symbol: "hourglass", text: host.loadProblem ?? "Loading the host’s settings…")
                }
            }
        }
        .onAppear(perform: host.load)
    }
}

/// What the edits will do, and Save.
struct HostSaveBar: View {
    let host: HostSettings

    var body: some View {
        let line = Self.line(problem: host.draft?.problem, hasChanges: host.hasChanges, status: host.status)
        HStack(spacing: Metrics.md) {
            SettingsNote(symbol: line.symbol, text: line.text, color: line.color)
            Spacer(minLength: Metrics.md)
            Button(action: save) {
                PillLabel(title: "Save", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(!host.canSave)
        }
        .padding(.horizontal, Metrics.xs)
    }

    static func line(problem: String?, hasChanges: Bool, status: HostSettings.Status?) -> (symbol: String, text: String, color: Color) {
        if let problem {
            return ("exclamationmark.triangle.fill", problem, Palette.danger)
        }
        if hasChanges {
            return ("pencil.circle.fill", "Unsaved changes. Saving applies them to the running host.", Palette.textSecondary)
        }
        switch status {
        case .applied:
            return ("checkmark.circle.fill", "Saved and applied to the running host.", Palette.success)
        case .savedForNextStart:
            return ("clock.fill", "Saved. Applies when the host next starts.", Palette.warning)
        case .failed(let message):
            return ("xmark.octagon.fill", message, Palette.danger)
        case nil:
            return ("lock.fill", "Stored in the host’s private config file (mode 0600).", Palette.textTertiary)
        }
    }

    func save() {
        Task { await host.save() }
    }
}
