import MCProtocol
import SwiftUI

/// The grant sheet (assistant spec §7.3): the user gives a standing grant here, and only here.
/// It says in plain words what the Supervisor may do, in which project and for which goal, the
/// limits, how long, and what it can never do. "Give grant" asks for Touch ID or the Mac's
/// password first. Escape or Cancel closes it and gives nothing.
struct GrantSheet: View {
    let model: AppModel
    let draft: GrantSheetDraft

    private var current: GrantSheetDraft { model.grants.sheet ?? draft }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Let the Supervisor act without asking")
                .font(Typography.headline)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: Self.place(current))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
            Picker("It may", selection: field(\.kind)) {
                Text("Start sessions from its briefs").tag(SupervisorGrant.Scope.Kind.startSessions)
                Text("Message the sessions it started").tag(SupervisorGrant.Scope.Kind.messageOwnSessions)
                Text("Interrupt or compact them").tag(SupervisorGrant.Scope.Kind.controlOwnSessions)
            }
            .onChange(of: current.kind, kindChanged)
            if current.kind != .controlOwnSessions {
                Stepper(value: field(\.count), in: current.counts) {
                    Text(verbatim: Self.countText(current))
                }
            }
            if current.kind == .startSessions {
                Toggle("Also in rules mode (plan mode always)", isOn: field(\.allowsRules))
                Toggle("Only in their own worktree", isOn: field(\.worktreeOnly))
            }
            Stepper(value: field(\.hours), in: 1...8) {
                Text(verbatim: "For \(current.hours) h")
            }
            Text(verbatim: "The Supervisor may " + GrantWords.scope(current.scope, project: current.projectPath, goal: current.goalTitle, hasGoal: current.goalId != nil) + ", for \(current.hours) h.")
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: GrantWords.never)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(minLength: Metrics.sm)
                Button(action: model.closeGrantSheet) {
                    PillLabel(title: "Cancel", symbol: nil, key: "esc")
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .keyboardShortcut(.cancelAction)
                Button(action: model.giveGrant) {
                    PillLabel(title: model.grants.giving ? "Giving…" : "Give grant", symbol: "key.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .primary))
                .disabled(current.draft == nil || model.grants.giving || !model.grantsAvailable)
            }
        }
        .disabled(model.grants.giving)
        .padding(Metrics.xl)
        .frame(width: 520)
        .background(Palette.canvas)
    }

    /// "Project octopod · goal Ship the release".
    static func place(_ draft: GrantSheetDraft) -> String {
        "Project " + GrantWords.project(draft.projectPath) + (draft.goalTitle.map { " · goal " + $0 } ?? " · any of its goals")
    }

    static func countText(_ draft: GrantSheetDraft) -> String {
        switch draft.kind {
        case .messageOwnSessions: "Up to \(draft.count) messages an hour"
        default: draft.count == 1 ? "At most 1 session" : "At most \(draft.count) sessions"
        }
    }

    /// Another kind: its count starts again at that kind's own default.
    func kindChanged(_ old: SupervisorGrant.Scope.Kind, _ kind: SupervisorGrant.Scope.Kind) {
        var next = current
        next.count = kind == .messageOwnSessions ? 4 : 1
        model.updateGrantSheet(next)
    }

    func field<Value>(_ path: WritableKeyPath<GrantSheetDraft, Value>) -> Binding<Value> {
        Binding(get: { current[keyPath: path] }, set: { value in
            var next = current
            next[keyPath: path] = value
            model.updateGrantSheet(next)
        })
    }
}

/// A grant the Supervisor proposed: what it would allow, and "Review and give…", which opens the
/// sheet filled in. The card itself gives nothing.
struct GrantProposalCard: View {
    let model: AppModel
    let draft: GrantDraft

    var body: some View {
        ActionCardFrame {
            Chip(text: "Proposed grant", tone: .accent, symbol: "key")
            CardFact(text: "May " + GrantWords.scope(
                draft.scope, project: draft.projectPath, goal: model.goalTitle(draft.goalId), hasGoal: draft.goalId != nil))
            if draft.goalId != nil, model.goalTitle(draft.goalId) == nil {
                CardFact(text: Self.unknownGoalText)
            }
            CardFact(text: InertActionModel.duration(draft.durationSeconds))
            if model.grantsAvailable {
                Button(action: review) {
                    PillLabel(title: "Review and give…", symbol: "key.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .help("Opens the grant sheet with this filled in. Nothing is granted until you give it there.")
            } else {
                Label(Self.offText, systemImage: "key.slash")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }

    static let offText = "Grants are off. Turn them on in Settings › Supervisor on the Studio."
    static let unknownGoalText = "For a goal this Mac's board doesn't show yet."

    func review() {
        model.openGrantSheet(proposed: draft)
    }
}

/// The grant sheet over the window while one is open.
struct GrantSheetHost: View {
    let model: AppModel

    var body: some View {
        if let draft = model.grants.sheet {
            ZStack {
                Color.black.opacity(0.25)
                    .ignoresSafeArea()
                    .onTapGesture(perform: model.closeGrantSheet)
                GrantSheet(model: model, draft: draft)
                    .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
                    .shadow(radius: 24)
            }
        }
    }
}
