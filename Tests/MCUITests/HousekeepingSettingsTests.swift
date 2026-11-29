import Foundation
import MCHost
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Settings › Housekeeping: on for a fresh install, every setting saved whole, and the
/// folder rows checked where they are typed.
@MainActor
@Suite(.serialized)
struct HousekeepingSettingsTests {
    static let fresh = HostConfig(
        projectRoots: ["~/code"], ntfy: NtfyConfig(server: URL(string: "https://ntfy.sh")!, topic: "topic-0123456789abcdef", enabled: false),
        claudePath: "/c", tmuxPath: "/t")
    static let never: WritableKeyPath<HousekeepingConfig, [String]> = \.exclusions
    static let marked: WritableKeyPath<HousekeepingConfig, [String]> = \.buildFolderProjects

    @Test func theSettingsPageShowsTheSwitchOnForAFreshInstall() {
        let draft = HostSettingsDraft(Self.fresh)
        #expect(draft.housekeeping == .standard && draft.housekeeping.cleansAutomatically)
        // Untouched, nothing is written.
        #expect(draft.applied(to: Self.fresh).housekeeping == nil)
        let view = Canvas(alignment: .top) {
            HousekeepingSettingsCard(draft: .constant(draft)).frame(width: 620)
        }
        assertAppearances(of: view, size: CGSize(width: 680, height: 820), named: "housekeeping-settings")
        var listed = draft
        _ = listed.addRow("/Users/someone/code/keep", to: Self.never)
        _ = listed.addRow("/Users/someone/code/site", to: Self.marked)
        listed.housekeeping.lowDiskGB = 25
        let withRows = Canvas(alignment: .top) {
            HousekeepingSettingsCard(draft: .constant(listed), volumeBytes: 500_000_000_000).frame(width: 620)
        }
        assertAppearances(of: withRows, size: CGSize(width: 680, height: 860), named: "housekeeping-settings-edited")
    }

    @Test func theCardSaysWhatGoesAndHow() {
        let text = HousekeepingSettingsCard.switchDetail
        #expect(text.contains("deleted for good") && text.contains("files git ignores in the worktree go with it"))
        #expect(text.contains("pushed, when the project has a remote"))
        #expect(HousekeepingSettingsCard.buildFolderDetail.contains("only in a checkout where Octopod ran a session in the last 90 days or one listed below"))
    }

    @Test func aStoredOffIsShownOffAndTurningItOnAgainIsKept() {
        var stored = Self.fresh
        stored.housekeeping = HousekeepingConfig(cleansAutomatically: false)
        var draft = HostSettingsDraft(stored)
        #expect(!draft.housekeeping.cleansAutomatically)
        draft.housekeeping.cleansAutomatically = true
        // Once stored, the settings stay written, even back at the standard values.
        #expect(draft.applied(to: stored).housekeeping == .standard)
    }

    @Test func theDraftRefusesValuesOutOfRange() {
        var draft = HostSettingsDraft(Self.fresh)
        draft.housekeeping.intervalHours = 0
        #expect(draft.problem == "The scan interval must be from 1 to 24 hours.")
        draft.housekeeping.intervalHours = 6
        draft.housekeeping.buildFolderProjects = ["relative"]
        #expect(draft.problem == "A folder here is a full path that starts with “/”.")
        // The ntfy checks still come first.
        draft.ntfyTopic = "bad topic"
        #expect(draft.problem == "The topic may use letters, digits, “-” and “_”, up to 64 characters.")
    }

    @Test func folderRowsAreCheckedWhereTheyAreTyped() {
        var draft = HostSettingsDraft(Self.fresh)
        #expect(HousekeepingFolderList.add("   ", to: &draft, list: Self.never) == "Type a folder first.")
        #expect(HousekeepingFolderList.add("code/app", to: &draft, list: Self.never) == "A folder here is a full path that starts with “/”.")
        #expect(HousekeepingFolderList.add("/a/../etc", to: &draft, list: Self.never) != nil)
        #expect(HousekeepingFolderList.add("-rf", to: &draft, list: Self.marked) != nil)
        #expect(draft.housekeeping.exclusions.isEmpty && draft.housekeeping.buildFolderProjects.isEmpty)
        // Spaces around a typed path are dropped; the same folder twice is listed once.
        #expect(HousekeepingFolderList.add("  /Users/someone/keep \n", to: &draft, list: Self.never) == nil)
        #expect(draft.addRow("/Users/someone/keep", to: Self.never) == nil)
        #expect(draft.housekeeping.exclusions == ["/Users/someone/keep"] && draft.housekeeping.buildFolderProjects.isEmpty)
        for index in 1..<HousekeepingConfig.maxExclusions { _ = draft.addRow("/folder/\(index)", to: Self.never) }
        #expect(draft.addRow("/one/more", to: Self.never) == "Each folder list holds at most 50 folders.")
        #expect(draft.addRow("/one/more", to: Self.marked) == nil)
        draft.removeRow("/Users/someone/keep", from: Self.never)
        #expect(draft.housekeeping.exclusions.count == HousekeepingConfig.maxExclusions - 1)
        // A folder picked on the Studio is added as its absolute path.
        #expect(HostSettingsDraft.exclusionPath(.success(URL(fileURLWithPath: "/Volumes/Work/../Work/src"))) == "/Volumes/Work/src")
        #expect(HostSettingsDraft.exclusionPath(.success(URL(string: "https://example.com/x")!)) == nil)
        #expect(HostSettingsDraft.exclusionPath(.failure(CocoaError(.userCancelled))) == nil)
    }

    @Test func theListAddsWhatIsPickedAndTheRowRemovesIt() {
        var draft = HostSettingsDraft(Self.fresh)
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let list = HousekeepingFolderList(draft: binding, list: Self.marked, title: "Also clean build folders in", empty: "")
        // Nothing typed: nothing is added.
        list.add()
        list.pick()
        #expect(draft.housekeeping.buildFolderProjects.isEmpty)
        list.picked(.success(URL(fileURLWithPath: "/Users/someone/code/site")))
        list.picked(.failure(CocoaError(.userCancelled)))
        #expect(draft.housekeeping.buildFolderProjects == ["/Users/someone/code/site"] && draft.housekeeping.exclusions.isEmpty)
        HousekeepingFolderRow(draft: binding, list: Self.marked, path: "/Users/someone/code/site").remove()
        #expect(draft.housekeeping.buildFolderProjects.isEmpty)
    }

    @Test func theLowDiskStepperLandsOnValidValuesWithinTheDisk() {
        #expect(HousekeepingSettingsCard.lowDiskLabel(nil) == "Automatic")
        #expect(HousekeepingSettingsCard.lowDiskLabel(25) == "25 GB")
        #expect(HousekeepingSettingsCard.amount(1, "hour") == "1 hour" && HousekeepingSettingsCard.amount(7, "day") == "7 days")
        // The cap is the disk, at most 1000 GB.
        #expect(HousekeepingSettingsCard.lowDiskCap(volumeBytes: nil) == 1_000)
        #expect(HousekeepingSettingsCard.lowDiskCap(volumeBytes: 4_000_000_000_000) == 1_000)
        #expect(HousekeepingSettingsCard.lowDiskCap(volumeBytes: 256_000_000_000) == 256)
        #expect(HousekeepingSettingsCard.lowDiskCap(volumeBytes: 1_000_000) == 5 && HousekeepingSettingsCard.lowDiskCap(volumeBytes: -1) == 1_000)
        // From a stored 7: up to 10, down to 5; from automatic up to 5; 5 down is automatic.
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 7, to: 12, cap: 1_000) == 10)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 7, to: 2, cap: 1_000) == 5)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: nil, to: 5, cap: 1_000) == 5)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 5, to: 0, cap: 1_000) == nil)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 10, to: 5, cap: 1_000) == 5)
        // Never past the disk; a stored value over it only goes down.
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 255, to: 260, cap: 256) == 256)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 300, to: 305, cap: 256) == 300)
        #expect(HousekeepingSettingsCard.lowDiskStepped(from: 300, to: 295, cap: 256) == 295)
        var draft = HostSettingsDraft(Self.fresh)
        let card = HousekeepingSettingsCard(draft: Binding(get: { draft }, set: { draft = $0 }), volumeBytes: 100_000_000_000)
        #expect(card.lowDisk.wrappedValue == 0)
        card.lowDisk.wrappedValue = 5
        #expect(draft.housekeeping.lowDiskGB == 5 && card.lowDisk.wrappedValue == 5)
        card.lowDisk.wrappedValue = 0
        #expect(draft.housekeeping.lowDiskGB == nil)
    }

    @Test func aConfigFileWithABadRowIsSaidInSettings() throws {
        let rig = try HostSettingsRig()
        var stored = try rig.stored
        stored.housekeeping = .standard
        try stored.save(to: rig.root.paths.config)
        // A row the file must not hold (hand-edited): the load fails and Settings say why.
        let text = try String(contentsOf: rig.root.paths.config, encoding: .utf8)
            .replacingOccurrences(of: #""exclusions":[]"#, with: #""exclusions":["relative"]"#)
        #expect(text.contains("relative"))
        try text.write(to: rig.root.paths.config, atomically: true, encoding: .utf8)
        rig.settings.load()
        #expect(rig.settings.draft == nil && rig.settings.loadProblem == HostSettings.invalidFile)
    }

    @Test func savingWritesTheWholeConfigAndReschedules() async throws {
        let rig = try HostSettingsRig()
        let settings = rig.settings!
        settings.load()
        #expect(settings.draft?.housekeeping.cleansAutomatically == true)
        settings.draft?.housekeeping.intervalHours = 2
        settings.draft?.housekeeping.lowDiskGB = 40
        settings.draft?.housekeeping.scratchpadDays = 3
        settings.draft?.housekeeping.buildFolderDays = 14
        #expect(settings.draft?.addRow("/Users/someone/keep", to: Self.never) == nil)
        #expect(settings.draft?.addRow("/Users/someone/site", to: Self.marked) == nil)
        #expect(settings.canSave)
        await settings.save()
        // Written whole, then the running host is asked to apply it (its next tick reschedules).
        #expect(try rig.stored.housekeeping == HousekeepingConfig(
            intervalHours: 2, lowDiskGB: 40, scratchpadDays: 3, buildFolderDays: 14, exclusions: ["/Users/someone/keep"],
            buildFolderProjects: ["/Users/someone/site"]))
        #expect(rig.reloads == 1 && settings.status == .applied && !settings.hasChanges)
        // A value out of range is never saved.
        settings.draft?.housekeeping.buildFolderDays = 0
        #expect(!settings.canSave)
        await settings.save()
        #expect(try rig.stored.housekeeping?.buildFolderDays == 14 && rig.reloads == 1)
    }
}
