import AppKit
import MCProtocol
import SwiftUI

/// The selected file's unified diff: a header with the file's actions, then hunks with
/// old and new line numbers, additions and removals tinted, and the unchanged stretches
/// git left out shown as a count. A hunk header folds its hunk.
struct ReviewDiffPane: View {
    @Bindable var review: ReviewModel

    var body: some View {
        VStack(spacing: 0) {
            if let row = review.selectedRow {
                ReviewDiffHeader(review: review, row: row)
                Rectangle().fill(Palette.stroke).frame(height: 1)
            }
            if let notice = Self.notice(review) {
                ReviewNotice(text: notice)
                Rectangle().fill(Palette.stroke).frame(height: 1)
            }
            if let note = Self.note(review) {
                ReviewNote(text: note)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(review.diffRows) { row in
                            ReviewDiffRowView(review: review, row: row)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, Metrics.sm)
                }
                .scrollPosition(id: $review.scrollTarget, anchor: .top)
            }
        }
    }

    /// What the pane says instead of a diff, if anything.
    static func note(_ review: ReviewModel) -> String? {
        guard review.selectedPath != nil else { return review.rows.isEmpty ? "" : "Select a file." }
        guard let diff = review.diff else { return "Loading diff…" }
        return ReviewDiffNote.text(diff, status: review.selectedRow?.status)
    }
}

extension ReviewDiffPane {
    /// What the host says it left out of the selected file's diff, if anything.
    static func notice(_ review: ReviewModel) -> String? {
        review.diff?.note.map { CardText.plain($0, maxLength: 200) }
    }
}

/// One quiet line above a diff: what the diff does not show.
struct ReviewNotice: View {
    let text: String

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "info.circle")
                .foregroundStyle(Palette.textSecondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
    }
}

/// A centered, quiet sentence filling the pane.
struct ReviewNote: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(Typography.secondary)
            .foregroundStyle(Palette.textSecondary)
            .multilineTextAlignment(.center)
            .padding(Metrics.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The file's path and actions: wrap, copy path, open file, ask the session.
struct ReviewDiffHeader: View {
    @Bindable var review: ReviewModel
    let row: ReviewFileRow
    var pasteboard: NSPasteboard = .general

    var body: some View {
        HStack(spacing: Metrics.sm) {
            ReviewStatusBadge(status: row.status)
            Text(verbatim: Self.title(row))
                .font(Typography.mono.weight(.medium))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: Metrics.sm)
            Toggle(isOn: $review.wrapsLines) {
                Image(systemName: "text.word.spacing")
            }
            .toggleStyle(.button)
            .help("Wrap long lines")
            Button(action: copyPath) {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textSecondary)
            .help("Copy path")
            .accessibilityLabel("Copy path")
            Button(action: review.openFile) {
                PillLabel(title: "Open file", symbol: "doc.text", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .disabled(row.status == .deleted)
            Button(action: review.beginAsk) {
                PillLabel(title: "Ask…", symbol: "bubble.left", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .help("Ask the session to… (prefilled with this file or hunk)")
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.sm)
    }

    /// "old → new" for a rename, else the path.
    static func title(_ row: ReviewFileRow) -> String {
        row.oldPath.map { $0 + " → " + row.path } ?? row.path
    }

    /// The path exactly as the host named it.
    func copyPath() {
        pasteboard.clearContents()
        pasteboard.setString(row.id, forType: .string)
    }
}

struct ReviewDiffRowView: View {
    let review: ReviewModel
    let row: ReviewDiffRow

    var body: some View {
        switch row {
        case .hunk(let index, let header, let collapsed):
            ReviewHunkHeader(review: review, index: index, header: header, collapsed: collapsed, isCurrent: index == review.currentHunk)
        case .line(_, let kind, let old, let new, let text):
            ReviewDiffLineView(kind: kind, old: old, new: new, text: text, wraps: review.wrapsLines)
        case .gap(_, let count):
            Text(verbatim: Self.gapText(count))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .padding(.horizontal, Metrics.md)
                .padding(.vertical, Metrics.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.neutralSoft)
        }
    }

    static func gapText(_ count: Int) -> String {
        "⋯ \(count) unchanged \(count == 1 ? "line" : "lines")"
    }
}

struct ReviewHunkHeader: View {
    let review: ReviewModel
    let index: Int
    let header: String
    let collapsed: Bool
    let isCurrent: Bool

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                Text(verbatim: header)
                    .font(Typography.monoSmall)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isCurrent ? Palette.accent : Palette.textSecondary)
            .padding(.horizontal, Metrics.md)
            .padding(.vertical, Metrics.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.accentSoft.opacity(isCurrent ? 1 : 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(ReviewDiffRow.hunkId(index))
        .help(collapsed ? "Show this hunk" : "Fold this hunk")
    }

    func toggle() {
        review.toggleHunk(index)
    }
}

/// One diff line: old and new numbers, the +/− marker and the text, tinted like `DiffView`.
struct ReviewDiffLineView: View {
    static let gutter: CGFloat = 44

    let kind: DiffHunkLine.Kind
    let old: Int?
    let new: Int?
    let text: String
    let wraps: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(verbatim: Self.number(old)).frame(width: Self.gutter, alignment: .trailing)
            Text(verbatim: Self.number(new)).frame(width: Self.gutter, alignment: .trailing)
            Text(verbatim: Self.marker(kind))
                .frame(width: 22)
                .foregroundStyle(DiffView.ink(Self.style(kind)))
            Text(verbatim: DiffLineView.display(text))
                .foregroundStyle(Self.ink(kind))
                .lineLimit(wraps ? nil : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typography.monoSmall)
        .foregroundStyle(Palette.textTertiary)
        .padding(.trailing, Metrics.md)
        .padding(.vertical, 1)
        .background(DiffView.fill(Self.style(kind)))
    }

    static func number(_ value: Int?) -> String {
        value.map(String.init) ?? ""
    }

    static func marker(_ kind: DiffHunkLine.Kind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .context, .noNewline: ""
        }
    }

    /// The W3 diff colours for this line.
    static func style(_ kind: DiffHunkLine.Kind) -> DiffLine.Kind {
        switch kind {
        case .added: .added
        case .removed: .removed
        case .context, .noNewline: .context
        }
    }

    static func ink(_ kind: DiffHunkLine.Kind) -> Color {
        kind == .noNewline ? Palette.textTertiary : Palette.textPrimary
    }
}
