import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// W4-ROOTS in Settings › Projects, on the Studio and on a laptop: the sources with their
/// kind and yield, and the add flow; "Add project source…" elsewhere; projects without git.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ProjectSourcesUITests {
    static let statuses = [
        ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 14),
        ProjectSourceStatus(source: ProjectSource(path: "~/clients", depth: 2), projectCount: 6, sharedCount: 1),
        ProjectSourceStatus(source: ProjectSource(path: "~/cad/followme", kind: .project), projectCount: 1),
        ProjectSourceStatus(source: ProjectSource(path: "/Volumes/Work/src"), projectCount: 0, problem: "Can’t be found on the Studio."),
        ProjectSourceStatus(source: ProjectSource(path: "~/empty"), projectCount: 0),
    ]

    let sent = SentMessages()
    static let tall = CGSize(width: 600, height: 1_000)

    /// The Projects page alone, tall enough for the whole add flow.
    static func page(_ shell: AppShell) -> some View {
        ProjectSettingsPage(host: shell.hostSettings, model: shell.model)
            .padding(Metrics.xxl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background { Backdrop(isWaiting: false) }
    }

    /// A shell for `role`, its sources fixed and its requests kept here.
    private func shell(_ rig: ShellRig, role: AppRole) async throws -> AppShell {
        let shell = try SettingsViewTests().shell(rig, role: role)
        if role == .client {
            await shell.lock.unlock()
        } else {
            await SettingsViewTests().settle(shell)
            shell.hostSettings?.load()
        }
        let sent = sent
        shell.model.projectSources.send = { sent.record($0) }
        shell.model.projectSources.settle = nil
        _ = shell.model.projectSources.apply(.projectSources(Self.statuses))
        return shell
    }

    /// The add flow mid-way: completing "~/c", with the Studio's preview of "~/cad".
    private func adding(_ model: AppModel) {
        let sources = model.projectSources
        sources.beginAdding()
        _ = sources.apply(.directoryListing(DirectoryListing(path: "~", names: ["cad", "clients", "code", "Documents"])))
        sources.draftPath = "~/c"
        _ = sources.apply(.projectSourcePreview(ProjectSourcePreview(
            path: "~/c", kind: .folder, depth: 1, refusal: "There’s no folder at that path on the Studio.")))
    }

    // MARK: Snapshots

    @Test func theProjectsPageOnALaptop() async throws {
        let rig = try ShellRig()
        let shell = try await shell(rig, role: .client)
        assertAppearances(of: SettingsView(shell: shell, section: .projects), size: SettingsView.size, named: "settings-projects-client")
    }

    @Test func theAddFlowOnALaptop() async throws {
        let rig = try ShellRig()
        let shell = try await shell(rig, role: .client)
        adding(shell.model)
        assertAppearances(of: Self.page(shell), size: Self.tall, named: "settings-projects-add")
    }

    @Test func theAddFlowWithAPreviewOnTheStudio() async throws {
        let rig = try ShellRig()
        let shell = try await shell(rig, role: .both)
        let sources = shell.model.projectSources
        sources.beginAdding()
        sources.draftPath = "~/cad"
        _ = sources.apply(.projectSourcePreview(ProjectSourcePreview(
            path: "~/cad", kind: .folder, depth: 1, projectCount: 3, sampleNames: ["bracket", "followme", "hinge"])))
        assertAppearances(of: Self.page(shell), size: Self.tall, named: "settings-projects-add-studio")
        // The home folder asks for confirmation; a refused add says why.
        sources.draftPath = "~"
        _ = sources.apply(.projectSourcePreview(ProjectSourcePreview(path: "~", kind: .folder, depth: 1, projectCount: 20, needsConfirmation: true)))
        sources.confirmsHome = true
        shell.model.addProjectSource()
        #expect(sources.isSubmitting)
        render(SettingsView(shell: shell, section: .projects)) // "Adding…"
        sources.submitFailed("That folder is already a project source.")
        render(SettingsView(shell: shell, section: .projects))
        // A refused removal, with the flow closed, shows under the list.
        sources.cancelAdding()
        sources.submitFailed("That folder isn’t a project source.")
        render(SettingsView(shell: shell, section: .projects))
        await shell.shutdown()
    }

    // MARK: Words

    @Test func eachSourceSaysWhatItYields() {
        let lines = Self.statuses.map(ProjectSourceRow.detail)
        #expect(lines.map(\.text) == [
            "Folder of projects · 14 projects",
            "Folder of projects · 2 levels · 6 projects (1 also in another source)",
            "Single project · 1 project",
            "Folder of projects · Can’t be found on the Studio.",
            "Folder of projects · No projects found",
        ])
        #expect(lines.map(\.isProblem) == [false, false, false, true, true])
    }

    @Test func thePreviewLineCoversEveryAnswer() {
        typealias Panel = ProjectSourceAddPanel
        #expect(Panel.previewLine(nil, path: "").text == "Type a folder on the Studio.")
        #expect(Panel.previewLine(nil, path: "~/a").text == "Checking on the Studio…")
        #expect(Panel.previewLine(ProjectSourcePreview(path: "/", kind: nil, depth: 1, refusal: "No."), path: "/").text == "No.")
        #expect(Panel.previewLine(ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1), path: "~/a").text.hasPrefix("No folders"))
        let few = ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1, projectCount: 2, sampleNames: ["x", "y"])
        #expect(Panel.previewLine(few, path: "~/a").text == "This would add 2 projects: x, y")
        let many = ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1, projectCount: 9, sampleNames: ["x"])
        #expect(Panel.previewLine(many, path: "~/a").text == "This would add 9 projects: x, …")
    }

    // MARK: Actions

    @Test func theControlsDriveTheFlow() async throws {
        let rig = try ShellRig()
        let shell = try await shell(rig, role: .both)
        let model = shell.model
        let sources = model.projectSources
        ProjectSourcesCard(model: model, host: shell.hostSettings).add()
        #expect(sources.isAdding)
        ProjectSourceChip(title: "", isOn: false, sources: sources, choice: .kind(.project)).select()
        ProjectSourceChip(title: "", isOn: false, sources: sources, choice: .depth(2)).select()
        #expect(sources.draftKind == .project && sources.draftDepth == 2)
        _ = sources.apply(.directoryListing(DirectoryListing(path: "~", names: ["code"])))
        ProjectSourceSuggestion(sources: sources, name: "code").choose()
        #expect(sources.draftPath == "~/code/")
        let field = ProjectSourcePathField(model: model)
        field.focus()
        field.reportFocus()
        field.endEditing()
        #expect(!model.isTextInputFocused)
        field.submit() // nothing previewed yet: nothing sent
        let panel = ProjectSourceAddPanel(model: model, host: shell.hostSettings)
        panel.pick()
        panel.picked(.success(URL(fileURLWithPath: rig.root.base.path + "/cad")))
        #expect(sources.draftPath == "~/cad/")
        ProjectSourceAddPanel(model: model, host: nil).picked(.success(URL(fileURLWithPath: "/x")))
        #expect(sources.draftPath == "~/cad/")
        ProjectSourceRow(model: model, status: Self.statuses[0]).remove() // sent to the Studio, which refuses it
        AddProjectSourceButton(model: model, style: .text).open()
        #expect(sources.pendingOpen)
        render(SettingsView(shell: shell, section: .general)) // takes the request: Projects
        #expect(!sources.pendingOpen)
        render(AddProjectSourceButton(model: model, style: .icon))
        await shell.shutdown()
    }

    @Test func textInputJoinsTheKeyboardCheck() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.setEditing(.projectSourcePath, true)
        #expect(model.isTextInputFocused && !model.rootTakesKeyboard)
    }

    private func render(_ view: some View) {
        #expect(renderPNG(NSHostingController(rootView: view), size: SettingsView.size) != nil)
    }
}
