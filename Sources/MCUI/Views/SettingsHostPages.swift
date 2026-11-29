import MCHost
import MCProtocol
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

/// The projects, what the sources suggest, and the sources (both Macs, P1), housekeeping
/// (the Studio only) and worktrees.
struct ProjectSettingsPage: View {
    let host: HostSettings?
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Projects", subtitle: "The projects you start sessions in, and the folders that suggest more.")
            ProjectListCard(model: model)
            ProjectSuggestionsCard(model: model)
            ProjectSourcesCard(model: model, host: host)
            if let host {
                HostSettingsGate(host: host) { draft in
                    HousekeepingSettingsCard(draft: draft)
                }
            }
            WorktreeDefaultCard(git: model.git)
        }
    }
}

/// Settings › Housekeeping (the Studio only): whether scheduled runs clean by themselves,
/// how often they run, when free space is low, how old scratchpads and build folders must
/// be, and the folders never touched. Every value is held in its range by its stepper.
struct HousekeepingSettingsCard: View {
    @Binding var draft: HostSettingsDraft

    var body: some View {
        SettingsCard(title: "Housekeeping") {
            SettingsRow(
                title: "Clean up automatically",
                detail: "At a quiet moment the Studio removes what it can tell is safe: worktrees Octopod made whose work is merged and pushed, old build folders and old scratchpads. Everything else waits for your click on Home."
            ) {
                SettingsSwitch(isOn: $draft.housekeeping.cleansAutomatically)
            }
            HousekeepingStepperRow(
                title: "Scan every", detail: "How often a scan runs, at the first quiet moment.",
                value: $draft.housekeeping.intervalHours, range: HousekeepingConfig.intervalHoursRange, unit: "hour")
            SettingsRow(title: "Low disk below", detail: "Under this much free space a run starts at once. Automatic is the larger of 10 GB and 5% of the disk.") {
                HousekeepingValueStepper(
                    label: Self.lowDiskLabel(draft.housekeeping.lowDiskGB), value: lowDisk,
                    range: 0...HousekeepingConfig.lowDiskGBRange.upperBound, step: Self.lowDiskStep)
            }
            HousekeepingStepperRow(
                title: "Scratchpads after", detail: "An agent’s scratch folder untouched this long goes to the Trash.",
                value: $draft.housekeeping.scratchpadDays, range: HousekeepingConfig.daysRange, unit: "day")
            HousekeepingStepperRow(
                title: "Build folders after", detail: "A build folder in a project untouched this long goes to the Trash. In a worktree Octopod made: one day.",
                value: $draft.housekeeping.buildFolderDays, range: HousekeepingConfig.daysRange, unit: "day")
            HousekeepingExclusionsEditor(draft: $draft)
            SettingsNote(
                symbol: "hand.raised.fill",
                text: "Never touched: anything with uncommitted, untracked or unpushed work, anything a session uses, transcripts, and anything outside your home folder, your projects and the scratch folder. Build folders and scratchpads go to the Trash; worktrees are removed through git.")
        }
    }

    static let lowDiskStep = 5

    /// The threshold's stepper: 0 is "Automatic".
    var lowDisk: Binding<Int> {
        Binding(get: { draft.housekeeping.lowDiskGB ?? 0 }, set: { draft.housekeeping.lowDiskGB = Self.lowDiskSetting($0) })
    }

    static func lowDiskSetting(_ stepped: Int) -> Int? {
        stepped > 0 ? stepped : nil
    }

    static func lowDiskLabel(_ gb: Int?) -> String {
        gb.map { "\($0) GB" } ?? "Automatic"
    }

    /// "1 hour", "6 hours", "1 day", "7 days".
    static func amount(_ value: Int, _ unit: String) -> String {
        "\(value) \(unit)\(value == 1 ? "" : "s")"
    }
}

/// A setting with a whole-number stepper.
struct HousekeepingStepperRow: View {
    let title: String
    let detail: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let unit: String

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            HousekeepingValueStepper(label: HousekeepingSettingsCard.amount(value, unit), value: $value, range: range, step: 1)
        }
    }
}

/// The value as text beside a stepper that keeps it in `range`.
struct HousekeepingValueStepper: View {
    let label: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int

    var body: some View {
        HStack(spacing: Metrics.md) {
            Text(verbatim: label)
                .font(Typography.numeric)
                .foregroundStyle(Palette.textPrimary)
                .frame(width: 84, alignment: .trailing)
            Stepper("", value: $value, in: range, step: step)
                .labelsHidden()
        }
    }
}

/// "Never touch": the folders listed, each with Remove, and a path to add, typed or picked.
/// A row that is not a full path is refused where it is typed.
struct HousekeepingExclusionsEditor: View {
    @Binding var draft: HostSettingsDraft
    @State private var typed = ""
    @State private var problem: String?
    @State private var picking = false

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: "Never touch")
            if draft.housekeeping.exclusions.isEmpty {
                SettingsNote(symbol: "folder", text: "No folders yet. Nothing inside a folder listed here is ever removed, not even by your click.")
            }
            ForEach(draft.housekeeping.exclusions, id: \.self) { path in
                HousekeepingExclusionRow(draft: $draft, path: path)
            }
            HStack(spacing: Metrics.sm) {
                SetupField(placeholder: "/path/to/folder", text: $typed, mono: true)
                    .onSubmit(add)
                Button(action: add) {
                    PillLabel(title: "Add", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                Button(action: pick) {
                    PillLabel(title: "Choose…", symbol: "folder", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
            if let problem {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: problem, color: Palette.danger)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], onCompletion: picked)
    }

    func add() {
        problem = Self.add(typed, to: &draft)
        if problem == nil { typed = "" }
    }

    func pick() {
        picking = true
    }

    func picked(_ result: Result<URL, any Error>) {
        guard let path = HostSettingsDraft.exclusionPath(result) else { return }
        problem = Self.add(path, to: &draft)
    }

    /// Adds `raw` without the spaces around it; why it cannot be added, or nil.
    static func add(_ raw: String, to draft: inout HostSettingsDraft) -> String? {
        draft.addExclusion(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// One "Never touch" folder, with Remove.
struct HousekeepingExclusionRow: View {
    @Binding var draft: HostSettingsDraft
    let path: String

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(Palette.textTertiary)
            Text(verbatim: TextSanitizer.plain(path, maxLength: HousekeepingConfig.maxExclusionBytes))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Metrics.md)
            Button(action: remove) {
                PillLabel(title: "Remove", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .fixedSize()
        }
    }

    func remove() {
        draft.removeExclusion(path)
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
