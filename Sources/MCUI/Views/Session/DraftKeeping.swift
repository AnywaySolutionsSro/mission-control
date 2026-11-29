import Foundation

/// What the composer keeps of a session's draft beyond its text: the caret or selection it
/// restores when it appears and reports as it moves, and ↑ / ↓ through the prompt history.
struct DraftKeeping {
    let selection: Range<Int>
    let selectionMoved: (Range<Int>) -> Void
    let recall: (PromptRecall) -> Bool
    /// The composer shows this text as a recalled prompt, unedited.
    let isRecalled: (String) -> Bool

    /// `sessionId`'s draft in `model`. Nothing here is read under observation: typing must
    /// not draw the session view again.
    @MainActor
    init(model: AppModel, sessionId: String) {
        selection = model.storedSelection(for: sessionId)
        selectionMoved = { model.setDraftSelection($0, for: sessionId) }
        // Through the key router (`AppModel.recallByKey`): the editor has checked the caret's edge.
        recall = { model.recallByKey($0, in: sessionId) }
        isRecalled = { model.isShowingRecalled($0, in: sessionId) }
    }
}
