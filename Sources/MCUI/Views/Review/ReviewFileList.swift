import MCProtocol
import SwiftUI

/// The review's left column: a filter field and the changed files with status and counts.
struct ReviewFileList: View {
    @Bindable var review: ReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ReviewFilterField(review: review)
                .padding([.horizontal, .top], Metrics.md)
            content
        }
        .background(Layers.rail)
    }

    @ViewBuilder private var content: some View {
        if let message = Self.placeholder(review) {
            Text(verbatim: message)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(Metrics.lg)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: Metrics.xxs) {
                    ForEach(review.rows) { row in
                        ReviewFileRowView(review: review, row: row, isSelected: row.id == review.selectedPath)
                    }
                    if let list = review.list, list.truncated {
                        Text(verbatim: "Showing the first \(list.files.count) of \(list.totalFiles) files.")
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                            .padding(Metrics.sm)
                    }
                }
                .padding(.horizontal, Metrics.sm)
                .padding(.bottom, Metrics.md)
            }
        }
    }

    /// What the column says instead of a list: loading, an error, no changes, no matches.
    static func placeholder(_ review: ReviewModel) -> String? {
        guard let list = review.list else { return review.isLoading ? "Loading changes…" : "No changes loaded." }
        if let error = list.error { return CardText.plain(error, maxLength: 160).capitalizedFirst + "." }
        if list.files.isEmpty { return "No changes against " + ReviewHeader.title(review.base) + "." }
        return review.rows.isEmpty ? "No files match the filter." : nil
    }
}

struct ReviewFilterField: View {
    @Bindable var review: ReviewModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(Palette.textTertiary)
            TextField("Filter files", text: $review.filter)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .focused($focused)
                .onChange(of: focused, reportFocus)
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: Metrics.controlHeight)
        .flatLayer(Capsule())
    }

    func reportFocus() {
        review.setEditing(focused)
    }
}

/// One file: status letter, name over directory, +/− counts or a note.
struct ReviewFileRowView: View {
    let review: ReviewModel
    let row: ReviewFileRow
    let isSelected: Bool

    var body: some View {
        Button(action: select) {
            HStack(alignment: .center, spacing: Metrics.sm) {
                ReviewStatusBadge(status: row.status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.name)
                        .font(Typography.secondary.weight(.medium))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: Self.location(row))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: Metrics.xs)
                ReviewCounts(row: row)
            }
            .padding(.horizontal, Metrics.sm)
            .padding(.vertical, Metrics.xs + 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: Self.accessibility(row)))
    }

    func select() {
        review.select(path: row.id)
    }

    /// "Sources/" or "from old/name.swift" for a rename, or "." at the top.
    static func location(_ row: ReviewFileRow) -> String {
        if let old = row.oldPath { return "from " + old }
        return row.directory.isEmpty ? "." : row.directory
    }

    static func accessibility(_ row: ReviewFileRow) -> String {
        [ReviewStatusBadge.word(row.status), row.path, ReviewCounts.text(row)].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct ReviewStatusBadge: View {
    let status: ChangeStatus

    var body: some View {
        let tone = Self.tone(status)
        Text(verbatim: status.letter)
            .font(Typography.chip)
            .foregroundStyle(tone.ink)
            .frame(width: 18, height: 18)
            .background(tone.fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .help(Self.word(status))
    }

    static func tone(_ status: ChangeStatus) -> (ink: Color, fill: Color) {
        switch status {
        case .added, .untracked, .copied: (Palette.success, Palette.successSoft)
        case .deleted: (Palette.danger, Palette.dangerSoft)
        case .renamed: (Palette.violet, Palette.violetSoft)
        case .modified, .typeChanged: (Palette.accent, Palette.accentSoft)
        case .unmerged: (Palette.warning, Palette.warningSoft)
        case .unknown: (Palette.textSecondary, Palette.neutralSoft)
        }
    }

    static func word(_ status: ChangeStatus) -> String {
        switch status {
        case .added: "Added"
        case .modified: "Modified"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .typeChanged: "Type changed"
        case .unmerged: "Unmerged"
        case .untracked: "Untracked"
        case .unknown: "Changed"
        }
    }
}

/// "+12 −3" in green and red, or the row's note.
struct ReviewCounts: View {
    let row: ReviewFileRow

    var body: some View {
        if let note = row.note {
            Text(verbatim: note)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
        } else {
            HStack(spacing: Metrics.xs) {
                if let added = row.added {
                    Text(verbatim: "+\(added)").foregroundStyle(Palette.success)
                }
                if let removed = row.removed {
                    Text(verbatim: "−\(removed)").foregroundStyle(Palette.danger)
                }
            }
            .font(Typography.numeric)
        }
    }

    static func text(_ row: ReviewFileRow) -> String {
        if let note = row.note { return note }
        return [row.added.map { "\($0) added" }, row.removed.map { "\($0) removed" }].compactMap { $0 }.joined(separator: ", ")
    }
}
