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
        ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 2, suggestions: [
            ProjectInfo(name: "octopus-site", path: "/Users/me/code/octopus-site"),
            // A plain folder (PRJ1): its row says "no git".
            ProjectInfo(name: "tide-tables", path: "/Users/me/code/tide-tables", hasGit: false),
        ]),
        ProjectSourceStatus(source: ProjectSource(path: "~/clients", depth: 2), projectCount: 6, sharedCount: 1),
        ProjectSourceStatus(source: ProjectSource(path: "~/cad/followme", kind: .project), projectCount: 1),
        ProjectSourceStatus(source: ProjectSource(path: "/Volumes/Work/src"), projectCount: 0, problem: "Can’t be found on the Studio."),
        ProjectSourceStatus(source: ProjectSource(path: "~/empty"), projectCount: 0),
        ProjectSourceStatus(source: ProjectSource(path: "~/code/mission-control", kind: .project), projectCount: 1),
        ProjectSourceStatus(
            source: ProjectSource(path: "~/code/gone", kind: .project), projectCount: 0, problem: "No longer a folder."),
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
        let lines = Self.statuses.prefix(5).map(ProjectSourceRow.detail)
        #expect(lines.map(\.text) == [
            "Folder · 2 suggestions",
            "Folder · 2 levels · 6 suggestions (1 also in another source)",
            "Folder · 1 suggestion",
            "Folder · Can’t be found on the Studio.",
            "Folder · Nothing new to suggest",
        ])
        #expect(lines.map(\.isProblem) == [false, false, false, true, false])
        let shared = ProjectSourceStatus(source: ProjectSource(path: "~/a"), projectCount: 0, sharedCount: 2)
        #expect(ProjectSourceRow.detail(shared).text == "Folder · Nothing new to suggest (2 also in another source)")
        #expect(ProjectSuggestionsButton.title(1) == "1 suggestion" && ProjectSuggestionsButton.title(3) == "3 suggestions")
    }

    @Test func thePreviewLineCoversEveryAnswer() {
        typealias Panel = ProjectSourceAddPanel
        #expect(Panel.previewLine(nil, path: "").text == "Type a folder on the Studio.")
        #expect(Panel.previewLine(nil, path: "~/a").text == "Checking on the Studio…")
        #expect(Panel.previewLine(ProjectSourcePreview(path: "/", kind: nil, depth: 1, refusal: "No."), path: "/").text == "No.")
        #expect(Panel.previewLine(ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1), path: "~/a").text == "No projects there yet: nothing to suggest.")
        let few = ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1, projectCount: 2, sampleNames: ["x", "y"])
        #expect(Panel.previewLine(few, path: "~/a").text == "This would suggest 2 projects: x, y")
        let many = ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1, projectCount: 9, sampleNames: ["x"])
        #expect(Panel.previewLine(many, path: "~/a").text == "This would suggest 9 projects: x, …")
        let single = ProjectSourcePreview(path: "~/a", kind: .folder, depth: 1, projectCount: 1, sampleNames: ["x"])
        #expect(Panel.previewLine(single, path: "~/a").text == "This would suggest 1 project: x")
        let one = ProjectSourcePreview(path: "~/a/x", kind: .project, depth: 1, projectCount: 1, sampleNames: ["x"])
        #expect(Panel.previewLine(one, path: "~/a/x").text == "This would add the project x.")
        let unnamed = ProjectSourcePreview(path: "~/a/x", kind: .project, depth: 1)
        #expect(Panel.previewLine(unnamed, path: "~/a/x").text == "This would add the project ~/a/x.")
    }

    @Test func theAddButtonSaysWhatItAdds() {
        let sources = ProjectSourcesModel()
        sources.settle = nil
        sources.beginAdding()
        #expect(ProjectSourceAddPanel.addTitle(sources) == "Add Source")
        sources.draftPath = "~/code/app"
        _ = sources.apply(.projectSourcePreview(ProjectSourcePreview(path: "~/code/app", kind: .project, depth: 1)))
        #expect(ProjectSourceAddPanel.addTitle(sources) == "Add Project")
        _ = sources.submission()
        #expect(ProjectSourceAddPanel.addTitle(sources) == "Adding…")
    }

    @Test func theProjectsAndSuggestionsCardsAct() async throws {
        let rig = try ShellRig()
        let shell = try await shell(rig, role: .both)
        let model = shell.model
        let sources = model.projectSources
        let site = sources.projectSuggestions[0]
        ProjectSuggestionRow(model: model, project: site, index: 1, isHighlighted: false).select()
        #expect(sources.highlightedSuggestion == 1)
        let suggestions = ProjectSuggestionsCard(model: model)
        suggestions.focus() // nothing asked for focus yet
        model.requestProjectSuggestions()
        suggestions.focus()
        #expect(suggestions.handle(FakeKeyPress(key: .upArrow, modifiers: [])) == .handled)
        #expect(suggestions.handle(FakeKeyPress(key: "x", modifiers: [])) == .ignored)
        render(ProjectSuggestionRow(model: model, project: site, index: 0, isHighlighted: true))
        render(ProjectSuggestionsButton(model: model)) // "2 suggestions"
        ProjectSuggestionRow(model: model, project: site, index: 0, isHighlighted: true).add()
        #expect(sources.addingProject == site.path)
        render(ProjectSettingsPage(host: shell.hostSettings, model: model)) // "Adding…"
        // `~/cad/followme` lies outside every folder source: it asks first.
        let outside = ExplicitProjectRow(model: model, status: sources.explicitProjects[0])
        outside.remove()
        #expect(sources.confirmingRemoval == "~/cad/followme")
        render(ProjectSettingsPage(host: shell.hostSettings, model: model)) // Keep / Remove
        outside.cancel()
        #expect(sources.confirmingRemoval == nil)
        #expect(ExplicitProjectRow.detail(sources.explicitProjects[0], confirming: true) == ExplicitProjectRow.outsideWarning)
        sources.removed = sources.explicitProjects[1].source
        render(ProjectSettingsPage(host: shell.hostSettings, model: model)) // the undo bar
        ProjectUndoBar(model: model, path: "~/x").undo()
        #expect(sources.removed == nil)
        sources.removed = sources.explicitProjects[1].source
        await ProjectListCard(model: model, undoAfter: .zero).dismissLater()
        #expect(sources.removed == nil)
        sources.projectError = "No."
        _ = sources.apply(.projectSources([]))
        render(ProjectSettingsPage(host: shell.hostSettings, model: model)) // both empty, with the error
        ProjectSuggestionsButton(model: model).open()
        #expect(sources.pendingOpen)
        render(ProjectSuggestionsButton(model: model))
        await shell.shutdown()
    }

    @Test func theUndoTimesOutOnlyWhenNotCancelled() async {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.projectSources.removed = ProjectSource(path: "~/a", kind: .project)
        let waiting = Task { await ProjectListCard(model: model, undoAfter: .zero).dismissLater() }
        waiting.cancel()
        await waiting.value
        #expect(model.projectSources.removed != nil)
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
        // PRJ1: the levels stay under Detect, whatever it detects, so the answer can change.
        #expect(ProjectSourceKindPicker.showsDepths(nil) && ProjectSourceKindPicker.showsDepths(.folder))
        #expect(!ProjectSourceKindPicker.showsDepths(.project))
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
