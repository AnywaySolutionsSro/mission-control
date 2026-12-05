import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W6: the inline approval card, dark and light.
@MainActor
struct InlineApprovalSnapshotTests {
    static let size = CGSize(width: 760, height: 300)

    func model(_ pending: [DecisionRecord], connection: ConnectionState = .connected) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(.sessions)
        model.select(session: SessionApprovalFixtures.session)
        return model
    }

    func stack(_ model: AppModel) -> some View {
        Canvas(alignment: .topLeading) {
            InlineApprovals(model: model, sessionId: SessionApprovalFixtures.session)
        }
    }

    @Test func oneApproval() {
        let model = model([SessionApprovalFixtures.pending[3]])
        assertAppearances(of: stack(model), size: Self.size, named: "inline-approval")
    }

    @Test func truncatedNeedsTheFullView() {
        let model = model([SessionApprovalFixtures.long(30)])
        assertAppearances(of: stack(model), size: Self.size, named: "inline-approval-full-view")
    }

    @Test func threeStackedOldestFirst() {
        let model = model(SessionApprovalFixtures.pending)
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 340), named: "inline-approvals-stacked")
    }

    @Test func replyingOffline() {
        let model = model([SessionApprovalFixtures.hostCut(31), SessionApprovalFixtures.pending[3]])
        model.beginReply()
        model.apply(.failed("ssh: connect timed out"))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 360), named: "inline-approval-replying-offline")
    }

    @Test func openedFullDetail() {
        let model = model([SessionApprovalFixtures.long(30)])
        model.openFullDetail(id: Fixtures.id(30))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 420), named: "inline-approval-opened")
    }
}
