import SwiftUI

/// A session's "Review changes (N)" button as one header item: it asks the host how many
/// files the session changed whenever it shows another session, and opens the review pane.
/// Place it with one line, `ReviewChangesButton(model: model, sessionId: session.id)`.
struct ReviewChangesButton: View {
    let model: AppModel
    let sessionId: String

    var body: some View {
        Button(action: openReview) {
            PillLabel(title: model.reviewButtonTitle(sessionId: sessionId), symbol: "doc.text.magnifyingglass", key: nil)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .fixedSize()
        .help("The session's changes: full diff and files")
        .onChange(of: sessionId, initial: true, refreshChangeCount)
    }

    func refreshChangeCount() {
        model.refreshChangeCount(sessionId: sessionId)
    }

    func openReview() {
        model.openReview(sessionId: sessionId)
    }
}
