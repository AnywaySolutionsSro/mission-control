import Foundation
import MCHost
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Settings › Housekeeping: on for a fresh install, every setting saved whole, and the
/// "Never touch" rows checked where they are typed.
@MainActor
@Suite(.serialized)
struct HousekeepingSettingsTests {
    static let fresh = HostConfig(
        projectRoots: ["~/code"], ntfy: NtfyConfig(server: URL(string: "https://ntfy.sh")!, topic: "topic-0123456789abcdef", enabled: false),
        claudePath: "/c", tmuxPath: "/t")

    @Test func theSettingsPageShowsTheSwitchOnForAFreshInstall() {
        let draft = HostSettingsDraft(Self.fresh)
        #expect(draft.housekeeping == .standard && draft.housekeeping.cleansAutomatically)
        // Untouched, nothing is written.
        #expect(draft.applied(to: Self.fresh).housekeeping == nil)
        let view = Canvas(alignment: .top) {
            HousekeepingSettingsCard(draft: .constant(draft)).frame(width: 620)
        }
        assertAppearances(of: view, size: CGSize(width: 680, height: 620), named: "housekeeping-settings")
        var listed = draft
        _ = listed.addExclusion("/Users/someone/code/keep")
        listed.housekeeping.lowDiskGB = 25
        let withRows = Canvas(alignment: .top) {
            HousekeepingSettingsCard(draft: .constant(listed)).frame(width: 620)
        }
        assertAppearances(of: withRows, size: CGSize(width: 680, height: 640), named: "housekeeping-settings-edited")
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
        draft.housekeeping.exclusions = ["relative"]
        #expect(draft.problem == "A folder to never touch is a full path that starts with “/”.")
        // The ntfy checks still come first.
        draft.ntfyTopic = "bad topic"
        #expect(draft.problem == "The topic may use letters, digits, “-” and “_”, up to 64 characters.")
    }

    @Test func exclusionRowsAreCheckedWhereTheyAreTyped() {
        var draft = HostSettingsDraft(Self.fresh)
        #expect(HousekeepingExclusionsEditor.add("   ", to: &draft) == "Type a folder first.")
        #expect(HousekeepingExclusionsEditor.add("code/app", to: &draft) == "A folder to never touch is a full path that starts with “/”.")
        #expect(HousekeepingExclusionsEditor.add("/a/../etc", to: &draft) != nil)
        #expect(HousekeepingExclusionsEditor.add("-rf", to: &draft) != nil)
        #expect(draft.housekeeping.exclusions.isEmpty)
        // Spaces around a typed path are dropped; the same folder twice is listed once.
        #expect(HousekeepingExclusionsEditor.add("  /Users/someone/keep \n", to: &draft) == nil)
        #expect(draft.addExclusion("/Users/someone/keep") == nil)
        #expect(draft.housekeeping.exclusions == ["/Users/someone/keep"])
        for index in 1..<HousekeepingConfig.maxExclusions { _ = draft.addExclusion("/folder/\(index)") }
        #expect(draft.addExclusion("/one/more") == "“Never touch” holds at most 50 folders.")
        draft.removeExclusion("/Users/someone/keep")
        #expect(draft.housekeeping.exclusions.count == HousekeepingConfig.maxExclusions - 1)
        // A folder picked on the Studio is added as its absolute path.
        #expect(HostSettingsDraft.exclusionPath(.success(URL(fileURLWithPath: "/Volumes/Work/../Work/src"))) == "/Volumes/Work/src")
        #expect(HostSettingsDraft.exclusionPath(.success(URL(string: "https://example.com/x")!)) == nil)
        #expect(HostSettingsDraft.exclusionPath(.failure(CocoaError(.userCancelled))) == nil)
    }

    @Test func theEditorAddsWhatIsPickedAndTheRowRemovesIt() {
        var draft = HostSettingsDraft(Self.fresh)
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let editor = HousekeepingExclusionsEditor(draft: binding)
        // Nothing typed: nothing is added.
        editor.add()
        editor.pick()
        #expect(draft.housekeeping.exclusions.isEmpty)
        editor.picked(.success(URL(fileURLWithPath: "/Users/someone/code/keep")))
        editor.picked(.failure(CocoaError(.userCancelled)))
        #expect(draft.housekeeping.exclusions == ["/Users/someone/code/keep"])
        HousekeepingExclusionRow(draft: binding, path: "/Users/someone/code/keep").remove()
        #expect(draft.housekeeping.exclusions.isEmpty)
    }

    @Test func theLowDiskStepperStartsAtAutomatic() {
        #expect(HousekeepingSettingsCard.lowDiskLabel(nil) == "Automatic")
        #expect(HousekeepingSettingsCard.lowDiskLabel(25) == "25 GB")
        #expect(HousekeepingSettingsCard.lowDiskSetting(0) == nil && HousekeepingSettingsCard.lowDiskSetting(5) == 5)
        #expect(HousekeepingSettingsCard.amount(1, "hour") == "1 hour" && HousekeepingSettingsCard.amount(7, "day") == "7 days")
        var draft = HostSettingsDraft(Self.fresh)
        let card = HousekeepingSettingsCard(draft: Binding(get: { draft }, set: { draft = $0 }))
        #expect(card.lowDisk.wrappedValue == 0)
        card.lowDisk.wrappedValue = 15
        #expect(draft.housekeeping.lowDiskGB == 15 && card.lowDisk.wrappedValue == 15)
        card.lowDisk.wrappedValue = 0
        #expect(draft.housekeeping.lowDiskGB == nil)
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
        #expect(settings.draft?.addExclusion("/Users/someone/keep") == nil)
        #expect(settings.canSave)
        await settings.save()
        // Written whole, then the running host is asked to apply it (its next tick reschedules).
        #expect(try rig.stored.housekeeping == HousekeepingConfig(
            intervalHours: 2, lowDiskGB: 40, scratchpadDays: 3, buildFolderDays: 14, exclusions: ["/Users/someone/keep"]))
        #expect(rig.reloads == 1 && settings.status == .applied && !settings.hasChanges)
        // A value out of range is never saved.
        settings.draft?.housekeeping.buildFolderDays = 0
        #expect(!settings.canSave)
        await settings.save()
        #expect(try rig.stored.housekeeping?.buildFolderDays == 14 && rig.reloads == 1)
    }
}
