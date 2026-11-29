import AppKit
import MCProtocol
import SwiftUI

/// Signs the host's agent in again from whichever Mac this is (spec §6.7, §9.3). No code is
/// typed here and no token ever reaches this Mac.
///
/// - Codex: the host sends the ChatGPT sign-in page. Open it here (on a client its callback
///   port is forwarded to the Studio first), sign in, and Codex on the Studio completes it.
/// - Claude: it signs in in a terminal on the Studio. "Open sign-in in terminal" has the host
///   open that terminal, and the sheet shows it: on the Studio directly, from another Mac
///   through the app's connection.
struct SignInSheet: View {
    @Bindable var model: AppModel
    let flow: LoginFlow
    /// Where the Studio is, for the terminal (nil on the Studio itself).
    var terminalHost: HostAddress?
    var pasteboard: NSPasteboard = .general

    static let codexIntro = "The sign-in runs on the Studio. Finish it in a browser here; nothing is stored on this Mac."
    static let claudeIntro = "Sign in to Claude in a terminal on the Studio."

    private var name: String { AgentBadge.style(for: flow.agent).label }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: Metrics.lg) {
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: "Sign in to " + name)
                        .font(Typography.headline)
                        .foregroundStyle(Palette.textPrimary)
                    AgentBadge(agent: flow.agent)
                    Spacer(minLength: 0)
                }
                Text(verbatim: flow.agent == .claude ? Self.claudeIntro : Self.codexIntro)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                phase
                buttons
            }
            .padding(Metrics.xl + 4)
            .frame(width: Metrics.sheetWidth)
            .flatLayer(
                RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous), fill: Layers.sheet,
                stroke: Palette.strokeStrong)
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
        }
    }

    @ViewBuilder private var phase: some View {
        switch flow.phase {
        case .starting:
            SignInStatus(symbol: nil, text: "Asking Codex on the Studio for its sign-in page…", tone: .neutral)
        case .prompt(let prompt):
            SignInLinkStep(link: prompt.link, onCopy: copy, onOpen: model.openLoginPage)
            if let code = prompt.userCode {
                SignInDeviceCode(code: code, countdown: prompt.countdown(now: model.now), onCopy: copy)
            } else {
                SignInOpening(opening: flow.opening, countdown: prompt.countdown(now: model.now))
            }
        case .terminal(let step):
            SignInTerminalStep(step: step, unavailable: model.signInTerminalUnavailable, host: terminalHost,
                               onOpen: model.openSignInTerminal)
        case .succeeded:
            SignInStatus(
                symbol: "checkmark.circle.fill", text: name + " is signed in. Its sessions pick it up on their own.",
                tone: .success)
        case .failed(let reason):
            SignInStatus(symbol: "exclamationmark.triangle.fill", text: "Sign-in failed: " + reason, tone: .danger)
        }
    }

    private var buttons: some View {
        HStack(spacing: Metrics.sm + 2) {
            Spacer(minLength: Metrics.sm)
            if case .failed = flow.phase {
                Button(action: model.retryLogin) { PillLabel(title: "Try again", symbol: "arrow.clockwise", key: nil) }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
            }
            Button(action: model.closeLogin) {
                PillLabel(title: flow.isFinished ? "Done" : "Cancel", symbol: nil, key: "esc")
            }
            .buttonStyle(PillStyle(kind: flow.isFinished ? .primary : .quiet))
            .fixedSize()
            .keyboardShortcut(.escape, modifiers: [])
        }
    }

    func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// Codex, step 1: the link, with Open in browser and Copy link; a link that failed the check
/// is described in red and can be neither copied nor opened.
struct SignInLinkStep: View {
    let link: LoginLink
    let onCopy: (String) -> Void
    let onOpen: () -> Void

    var body: some View {
        SignInStep(number: 1, title: "Open the sign-in page") {
            Text(verbatim: link.display)
                .font(link.url == nil ? Typography.secondary.weight(.semibold) : Typography.monoSmall)
                .foregroundStyle(link.url == nil ? Palette.danger : Palette.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(Metrics.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            if link.url != nil {
                HStack(spacing: Metrics.sm) {
                    Button(action: onOpen) {
                        PillLabel(title: "Open in browser", symbol: "safari", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .primary))
                    .fixedSize()
                    Button(action: copyLink) {
                        PillLabel(title: "Copy link", symbol: "doc.on.doc", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
                    Text(verbatim: "Opens in this Mac’s browser.")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
        }
    }

    /// Only a link that passed the check is ever copied.
    func copyLink() {
        if let url = link.url {
            onCopy(url.absoluteString)
        }
    }
}

/// Codex, step 2: where opening the page stands, and how long the link is valid.
struct SignInOpening: View {
    let opening: LoginOpening
    let countdown: String?

    static let waiting = "Sign in on the page. Codex on the Studio finishes the sign-in, and this sheet updates."

    var body: some View {
        SignInStep(number: 2, title: "Sign in on the page") {
            switch opening {
            case .idle:
                note(Self.waiting)
            case .opening:
                SignInStatus(symbol: nil, text: "Opening the page…", tone: .neutral)
            case .opened(let port):
                note(Self.waiting + (port.map { " Port \($0) is forwarded to the Studio until then." } ?? ""))
            case .failed(let reason):
                SignInStatus(symbol: "exclamationmark.circle.fill", text: reason, tone: .danger)
            }
            if let countdown {
                Label(countdown, systemImage: "timer")
                    .font(Typography.secondary.weight(.medium))
                    .foregroundStyle(Palette.warning)
                    .monospacedDigit()
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.secondary)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An older Studio's Codex device code, to enter on the page, and how long it stays valid.
struct SignInDeviceCode: View {
    let code: String
    let countdown: String?
    let onCopy: (String) -> Void

    var body: some View {
        SignInStep(number: 2, title: "Enter this code on the page") {
            HStack(spacing: Metrics.md) {
                Text(verbatim: code)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                Button(action: copyCode) {
                    PillLabel(title: "Copy", symbol: "doc.on.doc", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                Spacer(minLength: 0)
                if let countdown {
                    Label(countdown, systemImage: "timer")
                        .font(Typography.secondary.weight(.medium))
                        .foregroundStyle(Palette.warning)
                        .monospacedDigit()
                }
            }
        }
    }

    func copyCode() {
        onCopy(code)
    }
}

/// Claude: the button that has the Studio open its sign-in terminal, then that terminal.
struct SignInTerminalStep: View {
    let step: LoginFlow.TerminalStep
    let unavailable: String?
    let host: HostAddress?
    let onOpen: () -> Void

    static let howTo = "Open the page it shows, sign in, and paste the code back into the terminal. "
        + "This sheet updates when Claude reports it is signed in."
    static let terminalHeight: CGFloat = 240

    var body: some View {
        SignInStep(number: 1, title: "Sign in in a terminal on the Studio") {
            switch step {
            case .ready:
                HStack(spacing: Metrics.sm) {
                    Button(action: onOpen) {
                        PillLabel(title: "Open sign-in in terminal", symbol: "terminal", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .primary))
                    .fixedSize()
                    .disabled(unavailable != nil)
                    if let unavailable {
                        Text(verbatim: unavailable)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .opening:
                SignInStatus(symbol: nil, text: "Opening the terminal on the Studio…", tone: .neutral)
            case .open(let window):
                Text(verbatim: Self.howTo)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                TerminalPane(sessionName: window, host: host)
                    .frame(height: Self.terminalHeight)
                    .background(Palette.terminal, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            }
        }
    }
}

/// A numbered step of the sign-in.
struct SignInStep<Content: View>: View {
    let number: Int
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                StepBadge(number: number, state: .current)
                Text(verbatim: title.uppercased())
                    .font(Typography.section)
                    .tracking(Typography.sectionTracking)
                    .foregroundStyle(Palette.accent)
            }
            content
        }
    }
}

/// A status line: a spinner (no symbol) or a symbol, in its tone.
struct SignInStatus: View {
    let symbol: String?
    let text: String
    let tone: ChipTone

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            if let symbol {
                Image(systemName: symbol)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typography.body.weight(.medium))
        .foregroundStyle(tone == .neutral ? Palette.textSecondary : tone.foreground)
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.background, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }
}
