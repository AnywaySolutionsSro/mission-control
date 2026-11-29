import MCHost
import MCProtocol
import SwiftUI

/// Settings › Housekeeping (the Studio only): whether scheduled runs clean by themselves,
/// how often they run, when free space is low, how old scratchpads and build folders must
/// be, the projects whose build folders may go by themselves, and the folders never
/// touched. Every value is held in its range by its stepper. Housekeeping is on by
/// default, so the text here says exactly what goes and how.
struct HousekeepingSettingsCard: View {
    @Binding var draft: HostSettingsDraft
    /// The Studio's disk size from the last scan; caps the low-disk threshold.
    var volumeBytes: Int64?

    var body: some View {
        SettingsCard(title: "Housekeeping") {
            if let invalid = HostSettings.invalidFile(draft.housekeeping) {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: invalid, color: Palette.danger)
            }
            SettingsRow(title: "Clean up automatically", detail: Self.switchDetail) {
                SettingsSwitch(isOn: $draft.housekeeping.cleansAutomatically)
            }
            HousekeepingStepperRow(
                title: "Scan every", detail: "How often a scan runs, at the first quiet moment.",
                value: $draft.housekeeping.intervalHours, range: HousekeepingConfig.intervalHoursRange, unit: "hour")
            SettingsRow(title: "Low disk below", detail: "Under this much free space a run starts at once. Automatic is the larger of 10 GB and 5% of the disk.") {
                HousekeepingValueStepper(
                    label: Self.lowDiskLabel(draft.housekeeping.lowDiskGB), value: lowDisk,
                    range: 0...max(Self.lowDiskCap(volumeBytes: volumeBytes), draft.housekeeping.lowDiskGB ?? 0), step: Self.lowDiskStep)
            }
            HousekeepingStepperRow(
                title: "Scratchpads after", detail: "A scratch folder of a session Octopod ran, untouched this long, goes to the Trash.",
                value: $draft.housekeeping.scratchpadDays, range: HousekeepingConfig.daysRange, unit: "day")
            HousekeepingStepperRow(
                title: "Build folders after", detail: Self.buildFolderDetail,
                value: $draft.housekeeping.buildFolderDays, range: HousekeepingConfig.daysRange, unit: "day")
            HousekeepingFolderList(
                draft: $draft, list: \.buildFolderProjects, title: "Also clean build folders in",
                empty: "No folders. Add a project you edit outside Octopod to clean its build folders by itself too.")
            HousekeepingFolderList(
                draft: $draft, list: \.exclusions, title: "Never touch",
                empty: "No folders yet. Nothing inside a folder listed here is ever removed, not even by your click.")
            SettingsNote(symbol: "hand.raised.fill", text: Self.neverNote)
        }
    }

    static let switchDetail = "At a quiet moment the Studio removes what it can tell is safe. A worktree Octopod made goes through git once its session ended and its commits are merged (and pushed, when the project has a remote); files git ignores in the worktree go with it. Build folders in those worktrees are deleted for good. Old build folders and scratchpads go to the Trash. Everything else waits for your click on Home."

    static let buildFolderDetail = "A build folder untouched this long goes to the Trash, only in a checkout where Octopod ran a session in the last 90 days or one listed below; others wait for your click. In a worktree Octopod made: one day."

    static let neverNote = "Never touched: anything with uncommitted, untracked or unpushed work, anything a session uses, transcripts, and anything outside your home folder, your projects and the scratch folder."

    static let lowDiskStep = 5

    /// The highest threshold: the disk's size in GB, at most 1000.
    static func lowDiskCap(volumeBytes: Int64?) -> Int {
        let upper = HousekeepingConfig.lowDiskGBRange.upperBound
        guard let volumeBytes, volumeBytes > 0 else { return upper }
        return min(upper, max(Int(volumeBytes / 1_000_000_000), lowDiskStep))
    }

    /// The threshold's stepper: 0 is "Automatic". Each step lands on a multiple of 5 GB,
    /// whatever value was stored.
    var lowDisk: Binding<Int> {
        Binding(
            get: { draft.housekeeping.lowDiskGB ?? 0 },
            set: { draft.housekeeping.lowDiskGB = Self.lowDiskStepped(from: draft.housekeeping.lowDiskGB, to: $0, cap: Self.lowDiskCap(volumeBytes: volumeBytes)) })
    }

    /// The next multiple of 5 GB from `old` in the direction of `new`, within `cap`; nil
    /// (automatic) at 0.
    static func lowDiskStepped(from old: Int?, to new: Int, cap: Int) -> Int? {
        let current = old ?? 0
        let next = new > current ? (current / lowDiskStep + 1) * lowDiskStep : (current - 1) / lowDiskStep * lowDiskStep
        let kept = new > current ? min(next, max(cap, current)) : max(next, 0)
        return kept > 0 ? kept : nil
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

/// One folder list ("Never touch", "Also clean build folders in"): the folders, each with
/// Remove, and a path to add, typed or picked. A row that is not a full path is refused
/// where it is typed.
struct HousekeepingFolderList: View {
    @Binding var draft: HostSettingsDraft
    let list: WritableKeyPath<HousekeepingConfig, [String]>
    let title: String
    let empty: String
    @State private var typed = ""
    /// Why the last row could not be added, shown under the field.
    @State var problem: String?
    @State private var picking = false

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: title)
            if draft.housekeeping[keyPath: list].isEmpty {
                SettingsNote(symbol: "folder", text: empty)
            }
            ForEach(draft.housekeeping[keyPath: list], id: \.self) { path in
                HousekeepingFolderRow(draft: $draft, list: list, path: path)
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
        problem = Self.add(typed, to: &draft, list: list)
        if problem == nil { typed = "" }
    }

    func pick() {
        picking = true
    }

    func picked(_ result: Result<URL, any Error>) {
        guard let path = HostSettingsDraft.exclusionPath(result) else { return }
        problem = Self.add(path, to: &draft, list: list)
    }

    /// Adds `raw` without the spaces around it; why it cannot be added, or nil.
    static func add(_ raw: String, to draft: inout HostSettingsDraft, list: WritableKeyPath<HousekeepingConfig, [String]>) -> String? {
        draft.addRow(raw.trimmingCharacters(in: .whitespacesAndNewlines), to: list)
    }
}

/// One listed folder, with Remove.
struct HousekeepingFolderRow: View {
    @Binding var draft: HostSettingsDraft
    let list: WritableKeyPath<HousekeepingConfig, [String]>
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
        draft.removeRow(path, from: list)
    }
}
