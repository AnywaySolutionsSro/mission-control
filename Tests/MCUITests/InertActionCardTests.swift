import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// A1: the assistant's proposals in a build that has no button for them yet.
enum InertActionFixtures {
    static func brief(_ title: String, _ workflow: DelegationWorkflow = .implement, mode: PermissionMode = .plan,
                      isolation: SessionIsolation = .worktree) -> SessionBrief {
        SessionBrief(
            title: title, prompt: "Do the step, then stop and say what changed.", workflow: workflow, agent: nil, model: nil,
            effort: nil, mode: mode, isolation: isolation, stepId: nil)!
    }

    static let plan = ThreadAction.savePlan(PlanDraft(
        goalId: nil, goalTitle: "Ship CSV export", projectPath: ProjectFixtures.path,
        steps: [
            DraftStep(title: "Plan the export", workflow: .plan), DraftStep(title: "Build it", workflow: .implement, dependsOn: [0]),
            DraftStep(title: "Review it", workflow: .review, dependsOn: [1]),
        ],
        baseRevision: nil))

    static let grant = ThreadAction.giveGrant(GrantDraft(
        scope: .startSessions(max: 3, modes: [.plan, .rules], worktreeOnly: true), projectPath: ProjectFixtures.path,
        durationSeconds: 7_200)!)

    static let all: [ThreadAction] = [
        plan,
        .startBrief(brief("Build the CSV writer")),
        .startBriefs([brief("Build the CSV writer"), brief("Review the column order", .review, mode: .rules, isolation: .sameCheckout)]),
        .retireNote(noteId: Fixtures.id(7), reason: "Releases moved to Fridays.", replacement: "We release on Fridays."),
        .retireNote(noteId: Fixtures.id(8), reason: "The staging server is gone.", replacement: nil),
        grant,
    ]
}

@MainActor
struct InertActionCardTests {
    typealias F = InertActionFixtures

    func model(_ action: ThreadAction) -> InertActionModel? {
        InertActionModel(action)
    }

    @Test func everyNewActionSaysWhatItIsAndItsFacts() throws {
        let plan = try #require(model(F.plan))
        #expect(plan.title == "Proposed plan" && plan.facts == ["Ship CSV export", "3 steps"])
        let brief = try #require(model(F.all[1]))
        #expect(brief.title == "Proposed session")
        #expect(brief.facts == ["Build the CSV writer", "implement · plan mode · own worktree"])
        let batch = try #require(model(F.all[2]))
        #expect(batch.title == "Proposed sessions")
        #expect(batch.facts == ["2 sessions", "Build the CSV writer", "Review the column order"])
        let replace = try #require(model(F.all[3]))
        #expect(replace.title == "Proposed: replace a note" && replace.facts == ["Releases moved to Fridays."])
        let retire = try #require(model(F.all[4]))
        #expect(retire.title == "Proposed: retire a note" && retire.facts == ["The staging server is gone."])
        let grant = try #require(model(F.grant))
        #expect(grant.title == "Proposed grant")
        #expect(grant.facts == ["Start up to 3 sessions in plan or rules mode, in worktrees only", "mission-control", "For 2 h"])
        #expect(Set(F.all.compactMap(model).map(\.symbol)).count == 5)
    }

    @Test func anActionWithItsOwnCardOrNoneHasNoInertCard() {
        #expect(model(.unknown) == nil)
        #expect(model(.saveNote(projectPath: ProjectFixtures.path, text: "n")) == nil)
        #expect(model(.startSession(ideaId: nil, prompt: "p")) == nil)
        #expect(model(.replyToSession(sessionId: "s", text: "t")) == nil)
    }

    @Test func theWordsFollowTheNumbers() {
        #expect(InertActionModel.count(1, "step") == "1 step")
        #expect(InertActionModel.count(0, "step") == "0 steps")
        #expect(InertActionModel.count(4, "session") == "4 sessions")
        #expect(InertActionModel.duration(7_200) == "For 2 h")
        #expect(InertActionModel.duration(28_800) == "For 8 h")
        #expect(InertActionModel.duration(1_800) == "For 30 min")
        #expect(InertActionModel.duration(5_400) == "For 90 min")
        #expect(InertActionModel.duration(1) == "For 1 min")
        #expect(InertActionModel.scope(.startSessions(max: 1, modes: [.plan], worktreeOnly: false)) == "Start up to 1 session in plan mode")
        #expect(InertActionModel.scope(.messageOwnSessions(maxPerHour: 6)) == "Message the sessions it started, up to 6 an hour")
        #expect(InertActionModel.scope(.controlOwnSessions) == "Interrupt or compact the sessions it started")
        #expect(InertActionModel.conditions(of: F.brief("t", .research, mode: .rules, isolation: .sameCheckout))
            == "research · rules mode · project checkout")
    }

    @Test func hostileTextIsMadeInertAndBounded() throws {
        #expect(InertActionModel.fact("Ship\u{202E} it\u{1B}[31m now\nand more") == "Ship it now and more")
        #expect(InertActionModel.fact("") == "")
        #expect(InertActionModel.fact("-rf / --force") == "-rf / --force")
        let long = InertActionModel.fact(String(repeating: "é", count: 5_000))
        #expect(long.utf8.count <= BoardLimits.titleBytes && long.hasSuffix("…"))
        let emoji = InertActionModel.fact(String(repeating: "👩‍👩‍👧‍👦", count: 400))
        #expect(emoji.utf8.count <= BoardLimits.titleBytes)
        // A title that is nothing once cleaned is left out, not shown as an empty line.
        let hidden = try #require(model(.startBrief(F.brief("\u{200B}\u{202E}"))))
        #expect(hidden.facts == ["implement · plan mode · own worktree"])
        // A batch lists at most its four briefs after the count.
        let many = try #require(model(.startBriefs(Array(repeating: F.brief("Same"), count: 9))))
        #expect(many.facts == ["9 sessions", "Same", "Same", "Same", "Same"])
        #expect(many.facts.count == InertActionModel.maxFacts)
    }
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct InertActionCardSnapshotTests {
    /// A chip, the facts and "Open this in a newer Octopod": no button anywhere.
    @Test func aNewActionRendersAsAnInertCard() {
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(Array(InertActionFixtures.all.compactMap(InertActionModel.init).enumerated()), id: \.offset) { card in
                    InertActionCard(proposal: card.element)
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 860), named: "inert-action-cards")
    }
}
