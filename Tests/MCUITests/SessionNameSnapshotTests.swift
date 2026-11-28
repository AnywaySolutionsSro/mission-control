import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// W4-NAME, dark and light: the header's name field, a named session's header, New session's
/// Name step, and named sessions in the sidebar and the sessions list.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SessionNameSnapshotTests {
    typealias S = SwitchFixtures

    /// atelier's sessions, two of them named.
    static func named() -> AppModel {
        let model = S.model()
        model.apply(.event(seq: 2, .sessionUpdated(S.sessions[0].with(title: "Gallery grid"))))
        model.apply(.event(seq: 3, .sessionUpdated(S.sessions[1].with(title: "Header polish"))))
        return model
    }

    func header(_ model: AppModel, _ id: String) throws -> some View {
        let row = try #require(model.sessionRows.first { $0.id == id })
        return SessionHeader(model: model, session: row, isEnded: false, pane: .conversation)
            .padding(Metrics.lg)
            .background(Palette.canvas)
    }

    @Test func theHeaderRenameField() throws {
        let model = Self.named()
        model.openLiveView(sessionId: "s-7f3a")
        model.beginRename(sessionId: "s-7f3a")
        model.renameDraft = "Gallery grid spacing"
        assertAppearances(of: try header(model, "s-7f3a"), size: CGSize(width: 980, height: 90), named: "session-header-rename")
    }

    @Test func theHeaderOfANamedSession() throws {
        let model = Self.named()
        model.openLiveView(sessionId: "s-7f3a")
        assertAppearances(of: try header(model, "s-7f3a"), size: CGSize(width: 980, height: 90), named: "session-header-named")
    }

    @Test func newSessionWithAName() {
        let model = Models.typical()
        model.beginNewSession()
        model.goToNewSessionStep(.name)
        model.newSessionName = "Billing retries"
        assertAppearances(
            of: NewSessionSheet(model: model), size: PermissionModeSnapshotTests.sheet, named: "new-session-name")
    }

    /// A name the host would refuse, explained under the field.
    @Test func newSessionWithARefusedName() {
        let model = Models.typical()
        model.beginNewSession()
        model.newSessionName = "two\nlines"
        model.submitNewSession()
        assertAppearances(
            of: NewSessionSheet(model: model), size: PermissionModeSnapshotTests.sheet, named: "new-session-name-refused")
    }

    @Test func theSidebarShowsNames() {
        let model = Self.named()
        model.openLiveView(sessionId: "s-a111")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
                .padding(Metrics.windowInset)
                .background(Palette.canvas),
            size: CGSize(width: 260, height: 760),
            named: "sidebar-named-sessions"
        )
    }

    @Test func theSessionsListShowsNames() {
        let model = Self.named()
        model.openLiveView(sessionId: "s-a111")
        assertAppearances(
            of: SessionsBoard(model: model, host: nil).background(Palette.canvas),
            size: CGSize(width: 1180, height: 760),
            named: "sessions-list-named"
        )
    }
}
