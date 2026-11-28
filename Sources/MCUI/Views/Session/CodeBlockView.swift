import AppKit
import SwiftUI

/// Writes copied text somewhere: the system pasteboard in the app, a private one in tests.
public struct PasteboardWriter: Sendable {
    public let write: @MainActor @Sendable (String) -> Void

    public init(write: @escaping @MainActor @Sendable (String) -> Void) {
        self.write = write
    }

    /// Replaces the contents of the pasteboard called `name` with plain text.
    public static func pasteboard(_ name: NSPasteboard.Name) -> PasteboardWriter {
        PasteboardWriter { text in
            let pasteboard = NSPasteboard(name: name)
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    public static let general = pasteboard(.general)
}

/// A fenced code block: monospaced, selectable, scrolling sideways for long lines, on a
/// flat well with its language and a Copy button. Never highlighted: nothing evaluates
/// the code. VoiceOver reads "Code, <language>" and offers "Copy code".
public struct CodeBlockView: View {
    public static let copiedDuration: Duration = .seconds(1.5)
    static let copyActionName = "Copy code"
    static let plainLabel = "text"

    let language: String?
    let text: String
    let pasteboard: PasteboardWriter
    let copiedDuration: Duration
    @State private var copied: Bool

    public init(
        language: String?,
        text: String,
        pasteboard: PasteboardWriter = .general,
        copied: Bool = false,
        copiedDuration: Duration = CodeBlockView.copiedDuration
    ) {
        self.language = language
        self.text = text
        self.pasteboard = pasteboard
        self.copiedDuration = copiedDuration
        _copied = State(initialValue: copied)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(Palette.stroke).frame(height: 1)
            ScrollView(.horizontal) {
                Text(verbatim: text)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .lineSpacing(Metrics.xxs)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, Metrics.md)
                    .padding(.vertical, Metrics.sm + Metrics.xxs)
            }
            .scrollIndicators(.automatic)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous), fill: Palette.well)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.accessibilityLabel(language: language))
        .accessibilityAction(named: Text(Self.copyActionName), copy)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Text(language ?? Self.plainLabel)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Button(action: copy) {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(Typography.small)
                    .foregroundStyle(copied ? Palette.success : Palette.textSecondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.copyActionName)
            .accessibilityLabel(Self.copyActionName)
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
    }

    static func accessibilityLabel(language: String?) -> String {
        language.map { "Code, \($0)" } ?? "Code"
    }

    func copy() {
        performCopy()
    }

    /// Copies the code and shows "Copied" for `copiedDuration`; the task resets it.
    @discardableResult
    func performCopy() -> Task<Void, Never> {
        pasteboard.write(text)
        copied = true
        let duration = copiedDuration
        return Task { @MainActor in
            try? await Task.sleep(for: duration)
            copied = false
        }
    }
}
