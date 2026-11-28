import AppKit
import MCProtocol
import SwiftUI

/// The Review pane over a session: the changed files on the left, the selected file's
/// diff (or the file itself) on the right, and an ask bar that messages the session.
/// Keys: j/k file, n/p hunk, ⌘F find in the open file, Escape closes the innermost thing.
struct ReviewView: View {
    @Bindable var model: AppModel
    @Bindable var review: ReviewModel
    @FocusState private var keyboardFocused: Bool

    static let listWidth: CGFloat = 270

    var body: some View {
        VStack(spacing: 0) {
            ReviewHeader(review: review, onClose: close)
            Rectangle().fill(Palette.stroke).frame(height: 1)
            HStack(spacing: 0) {
                ReviewFileList(review: review)
                    .frame(width: Self.listWidth)
                Rectangle().fill(Palette.stroke).frame(width: 1)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if review.askDraft != nil {
                ReviewAskBar(model: model, review: review)
            }
        }
        .background(Palette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).strokeBorder(Palette.strokeStrong, lineWidth: 1))
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(phases: .down, action: handle)
        .onAppear(perform: focusKeyboard)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review changes")
    }

    @ViewBuilder private var detail: some View {
        if let viewer = review.viewer {
            FileViewerPane(review: review, viewer: viewer)
        } else {
            ReviewDiffPane(review: review)
        }
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        review.handle(KeyInput(event), onClose: close) ? .handled : .ignored
    }

    func close() {
        model.closeReview()
    }

    func focusKeyboard() {
        keyboardFocused = true
    }
}

/// Title, base choice, file count and the close button.
struct ReviewHeader: View {
    @Bindable var review: ReviewModel
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text("Review changes")
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.subtitle(review))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Metrics.md)
            Picker("Compare with", selection: baseBinding) {
                ForEach(ReviewBase.allCases, id: \.self) { base in
                    Text(verbatim: Self.title(base)).tag(base)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Button(action: review.refresh) {
                PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            Button(action: onClose) {
                PillLabel(title: "Close", symbol: nil, key: "esc")
            }
            .buttonStyle(PillStyle(kind: .quiet))
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
    }

    var baseBinding: Binding<ReviewBase> {
        Binding(get: getBase, set: review.choose(base:))
    }

    func getBase() -> ReviewBase {
        review.base
    }

    static func title(_ base: ReviewBase) -> String {
        switch base {
        case .head: "HEAD"
        case .sessionStart: "Session start"
        case .upstream: "Upstream"
        }
    }

    /// "s-1 · 4 files vs HEAD (1a2b3c4d5e6f)".
    static func subtitle(_ review: ReviewModel) -> String {
        var parts = [review.sessionName]
        if !review.countText.isEmpty { parts.append(review.countText) }
        if let commit = review.list?.baseCommit {
            parts.append("vs \(title(review.base)) (\(CardText.plain(commit, maxLength: 16)))")
        }
        return parts.joined(separator: " · ")
    }
}

/// "Ask the session to…": a one-line message prefilled with the file or hunk reference.
struct ReviewAskBar: View {
    @Bindable var model: AppModel
    @Bindable var review: ReviewModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "bubble.left")
                .foregroundStyle(Palette.textTertiary)
            TextField("Ask the session to…", text: draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .lineLimit(1...4)
                .focused($focused)
                .onSubmit(send)
                .onChange(of: focused, reportFocus)
                .onAppear(perform: focus)
            Button(action: review.cancelAsk) {
                PillLabel(title: "Cancel", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            Button(action: send) {
                PillLabel(title: "Send", symbol: "arrow.up", key: "↩")
            }
            .buttonStyle(PillStyle(kind: .primary))
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(Rectangle(), fill: Layers.panel, stroke: Palette.stroke)
    }

    var draft: Binding<String> {
        Binding(get: currentDraft, set: setDraft)
    }

    func currentDraft() -> String {
        review.askDraft ?? ""
    }

    func setDraft(_ text: String) {
        review.askDraft = text
    }

    func send() {
        model.sendReviewAsk()
    }

    func focus() {
        focused = true
    }

    func reportFocus() {
        review.setEditing(focused)
    }
}
