import AppKit
import MCProtocol
import SwiftUI

/// Opens a link in this Mac's browser (`NSWorkspace`), replaceable in tests.
@MainActor
protocol URLOpening {
    @discardableResult func open(_ url: URL) -> Bool
}

extension NSWorkspace: URLOpening {}

/// Signs the host's agent in again from whichever Mac this is (research lifecycle.md §7.2).
/// The host runs the agent's sign-in in a hidden window and sends its link here: Copy it,
/// or open it in this Mac's browser. Codex shows a device code to enter on that page, with
/// its expiry; Claude's page shows a code to paste back into the field, which is sent to the
/// host and cleared at once. No token ever reaches this Mac.
struct SignInSheet: View {
    @Bindable var model: AppModel
    let flow: LoginFlow
    var opener: any URLOpening = NSWorkspace.shared
    var pasteboard: NSPasteboard = .general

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
                Text(verbatim: "The sign-in runs on the host. Finish it in a browser here; nothing is stored on this Mac.")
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
            SignInStatus(symbol: nil, text: "Opening the sign-in on the host…", tone: .neutral)
        case .prompt(let prompt):
            SignInLinkStep(link: prompt.link, onCopy: copy, onOpen: open)
            if let code = prompt.userCode {
                SignInDeviceCode(code: code, countdown: prompt.countdown(now: model.now), onCopy: copy)
            } else {
                SignInCodeField(model: model, agentName: name)
            }
        case .submitting:
            SignInStatus(symbol: nil, text: "Checking the code on the host…", tone: .neutral)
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

    func open(_ url: URL) {
        opener.open(url)
    }
}

/// Step 1: the link, with Copy and Open in browser; a link that failed the check is
/// described in red and can be neither copied nor opened.
struct SignInLinkStep: View {
    let link: LoginLink
    let onCopy: (String) -> Void
    let onOpen: (URL) -> Void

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
                    Button(action: openLink) {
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

    /// Only a link that passed the check is ever opened or copied.
    func openLink() {
        if let url = link.url {
            onOpen(url)
        }
    }

    func copyLink() {
        if let url = link.url {
            onCopy(url.absoluteString)
        }
    }
}

/// Codex: the device code to enter on the page, and how long it stays valid.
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


/// Claude: the field for the code its page shows. Hidden as it is typed, sent with Return
/// or the button, and cleared straight after.
struct SignInCodeField: View {
    @Bindable var model: AppModel
    let agentName: String

    var body: some View {
        SignInStep(number: 2, title: "Paste the code the page shows") {
            HStack(spacing: Metrics.sm) {
                SecureField("Code from the sign-in page", text: $model.loginCode)
                    .textFieldStyle(.plain)
                    .font(Typography.mono)
                    .padding(.horizontal, Metrics.md)
                    .frame(height: 32)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                            .strokeBorder(model.loginCodeError == nil ? Palette.stroke : Palette.danger, lineWidth: 1))
                    .onSubmit(model.submitLoginCode)
                Button(action: model.submitLoginCode) {
                    PillLabel(title: "Sign in", symbol: "arrow.right.circle.fill", key: "↩")
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .disabled(model.loginCode.isEmpty)
            }
            if let error = model.loginCodeError {
                SignInStatus(symbol: "exclamationmark.circle.fill", text: error, tone: .danger)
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
