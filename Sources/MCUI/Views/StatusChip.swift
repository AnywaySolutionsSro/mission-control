import MCProtocol
import SwiftUI

/// Chip colours, one per meaning. `signal` (amber) is only ever "waiting on you";
/// `violet` and `teal` only name an agent.
enum ChipTone: CaseIterable {
    case signal, accent, success, danger, neutral, violet, teal

    var foreground: Color {
        switch self {
        case .signal: Palette.warning
        case .accent: Palette.accent
        case .success: Palette.success
        case .danger: Palette.danger
        case .neutral: Palette.textSecondary
        case .violet: Palette.violet
        case .teal: Palette.teal
        }
    }

    var background: Color {
        switch self {
        case .signal: Palette.signalSoft
        case .accent: Palette.accentSoft
        case .success: Palette.successSoft
        case .danger: Palette.dangerSoft
        case .neutral: Palette.neutralSoft
        case .violet: Palette.violetSoft
        case .teal: Palette.tealSoft
        }
    }
}

/// A small capsule with an optional dot or symbol.
struct Chip: View {
    let text: String
    let tone: ChipTone
    var symbol: String?
    var uppercase = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            } else {
                Circle().frame(width: Metrics.dotSize, height: Metrics.dotSize)
            }
            Text(verbatim: uppercase ? text.uppercased() : text)
                .font(uppercase ? Typography.chip : Typography.small.weight(.semibold))
                .tracking(uppercase ? Typography.chipTracking : 0)
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, 3)
        .background(tone.background, in: Capsule())
    }
}

/// Which agent runs a session, always shown next to it: a glyph and label in the agent's
/// identity tint (Claude violet, Codex teal), never a state colour.
struct AgentBadge: View {
    let agent: AgentKind

    var body: some View {
        let style = Self.style(for: agent)
        HStack(spacing: 3) {
            Image(systemName: style.symbol)
                .font(.system(size: 8.5, weight: .bold))
            Text(verbatim: style.label)
                .font(Typography.small.weight(.medium))
        }
        .foregroundStyle(style.tone.foreground)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(style.tone.background, in: Capsule())
        .fixedSize()
        .help(style.label + " session")
    }

    /// The agent's name inside a sentence: "Claude", "Codex", or "the agent".
    static func name(for agent: AgentKind) -> String {
        agent == .unknown ? "the agent" : style(for: agent).label
    }

    /// The agent's name opening a sentence: "Claude", "Codex", or "The agent".
    static func subject(for agent: AgentKind) -> String {
        agent == .unknown ? "The agent" : style(for: agent).label
    }

    static func style(for agent: AgentKind) -> (label: String, symbol: String, tone: ChipTone) {
        switch agent {
        case .claude: ("Claude", "asterisk", .violet)
        case .codex: ("Codex", "chevron.left.forwardslash.chevron.right", .teal)
        case .unknown: ("Agent", "questionmark", .neutral)
        }
    }
}

/// A session's status: blue while working, amber while it waits on you, red when it
/// failed, green when done, quiet when idle (also when idle with background work, which
/// says so: the agent continues by itself, nothing waits on you).
struct StatusChip: View {
    let status: SessionStatus
    /// Tasks running in the background of an idle session; 0 otherwise.
    var background = 0

    init(status: SessionStatus, background: Int = 0) {
        self.status = status
        self.background = background
    }

    init(row: SessionRowModel) {
        self.init(status: row.status, background: row.showsBackground ? row.backgroundTasks.count : 0)
    }

    var body: some View {
        let style = Self.style(for: status, background: background)
        Chip(text: style.label, tone: style.tone, symbol: style.symbol)
    }

    /// The background variant only for an idle session with something running.
    static func style(for status: SessionStatus, background: Int) -> (label: String, tone: ChipTone, symbol: String?) {
        guard status == .idle, background > 0 else { return style(for: status) }
        return ("\(background) in background", .neutral, "ellipsis")
    }

    static func style(for status: SessionStatus) -> (label: String, tone: ChipTone, symbol: String?) {
        switch status {
        case .waitingOnMe: ("waiting on you", .signal, nil)
        case .working: ("working", .accent, "waveform")
        case .idle: ("idle", .neutral, nil)
        case .done: ("done", .success, "checkmark")
        case .errored: ("errored", .danger, "exclamationmark")
        case .interrupted: ("interrupted", .signal, "arrow.counterclockwise")
        case .unknown: ("unknown", .neutral, nil)
        }
    }
}

/// The amber `WAITING 12m` chip on a card, ticking with the model's clock.
struct WaitingChip: View {
    let model: AppModel
    let since: Date

    var body: some View {
        Chip(
            text: "WAITING " + Age.format(from: since, to: model.now),
            tone: .signal,
            uppercase: true
        )
    }
}
