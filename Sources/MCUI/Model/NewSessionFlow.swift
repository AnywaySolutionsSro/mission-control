import MCProtocol
import SwiftUI

/// Whether the New session panel starts a new conversation or resumes a saved one.
public enum NewSessionMode: String, CaseIterable, Sendable {
    case start, resume

    var title: String {
        switch self {
        case .start: "New"
        case .resume: "Resume"
        }
    }

    var symbol: String {
        switch self {
        case .start: "plus.bubble"
        case .resume: "clock.arrow.circlepath"
        }
    }

    /// The steps the keyboard walks in this mode; the agent step only when there is a choice.
    /// Resuming shows the permission mode too, so the mode it resumes in is never a surprise.
    func steps(showsAgent: Bool) -> [NewSessionStep] {
        switch self {
        case .start:
            showsAgent ? [.project, .agent, .permissions, .name, .prompt] : [.project, .permissions, .name, .prompt]
        case .resume: [.project, .permissions, .conversation]
        }
    }
}

/// The New session panel's steps, in the order the keyboard walks them.
public enum NewSessionStep: String, CaseIterable, Sendable {
    case project, agent, permissions, prompt, conversation
    /// The session's optional name (W4-NAME): Return moves on to the prompt, empty or not.
    case name

    var title: String {
        switch self {
        case .project: "Project"
        case .agent: "Agent"
        case .permissions: "Permissions"
        case .prompt: "First prompt"
        case .name: "Name"
        case .conversation: "Conversation"
        }
    }

    /// The keys that work in this step, shown while it is the current one.
    var keyHint: String {
        switch self {
        case .project: "↑↓ choose · type to jump · ↩ next"
        case .agent: "←→ or 1–2 choose · ↩ next"
        case .permissions: "←→ or 1–4 choose · ↩ next"
        case .prompt: "↩ start · ⇧↩ new line"
        case .name: "optional · ↩ next · ⌘↩ start"
        case .conversation: "↑↓ choose · ↩ resume"
        }
    }
}

/// What a key does in the New session panel.
public enum NewSessionKey: Equatable, Sendable {
    case cancel, start, confirm, nextStep, previousStep
    case move(Int)
    case typeAhead(Character)
    case pickMode(PermissionMode)
    /// 1–2 in the agent step: the agent at that place.
    case pickAgent(Int)
}

/// The New session panel's keys. Return confirms a step, Tab and Shift-Tab move between
/// steps, ⌘↩ starts from any step and Escape cancels. The project step moves with ↑↓ (or
/// `j`/`k` unless a name is being typed) and jumps to a typed name; the permission step
/// moves with the arrows and picks with 1–4. In the prompt step the text editor has the keys.
public enum NewSessionKeyMap {
    static let backtab: Character = "\u{19}"

    public static func key(for input: KeyInput, step: NewSessionStep, isTyping: Bool) -> NewSessionKey? {
        let key = input.key
        if input.modifiers == .command {
            return key == KeyEquivalent.return.character ? .start : nil
        }
        if key == backtab || (key == KeyEquivalent.tab.character && input.modifiers == .shift) {
            return .previousStep
        }
        if input.modifiers.isEmpty, let common = common[key] {
            return common
        }
        guard input.modifiers.isEmpty || input.modifiers == .shift else { return nil }
        switch step {
        case .project: return projectKey(key, plain: input.modifiers.isEmpty, isTyping: isTyping)
        case .agent: return input.modifiers.isEmpty ? agentKey(key) : nil
        case .permissions: return input.modifiers.isEmpty ? permissionKey(key) : nil
        case .conversation: return input.modifiers.isEmpty ? projectMoves[key].map(NewSessionKey.move) : nil
        case .prompt, .name: return nil
        }
    }

    private static let common: [Character: NewSessionKey] = [
        KeyEquivalent.escape.character: .cancel,
        KeyEquivalent.return.character: .confirm,
        KeyEquivalent.tab.character: .nextStep,
    ]

    private static func projectKey(_ key: Character, plain: Bool, isTyping: Bool) -> NewSessionKey? {
        if plain, let offset = projectMoves[key], !(isTyping && key.isLetter) {
            return .move(offset)
        }
        return key.isLetter || key.isNumber || "-_.".contains(key) ? .typeAhead(key) : nil
    }

    private static func agentKey(_ key: Character) -> NewSessionKey? {
        if let offset = permissionMoves[key] {
            return .move(offset)
        }
        guard let digit = key.wholeNumberValue, (1...2).contains(digit) else { return nil }
        return .pickAgent(digit - 1)
    }

    private static let projectMoves: [Character: Int] = [
        KeyEquivalent.upArrow.character: -1,
        KeyEquivalent.downArrow.character: 1,
        "k": -1,
        "j": 1,
    ]

    private static func permissionKey(_ key: Character) -> NewSessionKey? {
        if let offset = permissionMoves[key] {
            return .move(offset)
        }
        guard let digit = key.wholeNumberValue, PermissionModeStyle.startModes.indices.contains(digit - 1) else { return nil }
        return .pickMode(PermissionModeStyle.startModes[digit - 1])
    }

    private static let permissionMoves: [Character: Int] = [
        KeyEquivalent.leftArrow.character: -1,
        KeyEquivalent.upArrow.character: -1,
        KeyEquivalent.rightArrow.character: 1,
        KeyEquivalent.downArrow.character: 1,
    ]
}

/// Checks a first prompt the way the host does (`HostEngine.checkPrompt`), so a prompt it
/// would refuse is explained in the panel instead of failing after the panel closed.
public enum NewSessionPrompt {
    public static func problem(_ prompt: String, agent: AgentKind) -> String? {
        let name = AgentBadge.subject(for: agent)
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return nil
        }
        if trimmed.utf8.first == UInt8(ascii: "-") {
            return "A prompt can’t start with “-”: \(name) would read it as an option."
        }
        if !trimmed.contains(where: \.isWhitespace) {
            return "Write at least two words: \(name) reads a single word as a command."
        }
        return nil
    }
}
