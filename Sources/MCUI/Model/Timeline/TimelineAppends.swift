import Foundation
import MCProtocol

/// What a watched conversation needs to take `ServerMessage.timelineAppend` (spec §8a.7):
/// the host's own text of the items that may still grow, and the order items first came
/// in, so that a client that missed an append can ask for the conversation again from just
/// before that item.
///
/// It sees every batch before the frame coalescer (`AppModel.applyTimeline`), so an append
/// counts from the newest text even while the batch that carried it waits for the frame.
/// The store's own text is bounded for drawing (`TimelineText.bounded`) and is never the
/// base for an offset.
struct TimelineAppends {
    /// Items whose text is kept, the least recently updated forgotten first: as many as the
    /// host remembers per watcher (`Watcher.maxSentTexts`), so an append the host sends
    /// always finds its base here.
    static let keptTexts = 32
    /// Ids kept in arrival order, to name the one before an item.
    static let keptIds = 512
    /// The longest text an append may build, in UTF-8 bytes (the host's own cap is lower).
    static let maxTextBytes = 2 * 1_024 * 1_024

    /// One item's text as the host has it, and its length in Unicode scalars.
    struct Base {
        let item: TimelineItem
        let text: String
        let scalars: Int
    }

    /// What became of an append.
    enum Outcome: Equatable {
        /// The item with the text added: apply it as the host's own.
        case item(TimelineItem)
        /// The offset does not match what is held: ask for the item again.
        case mismatch
        /// The item is being asked for again already: the append is dropped.
        case ignored
    }

    private var texts: [String: Base] = [:]
    private var textOrder: [String] = []
    private var ids: [String] = []
    private var known: Set<String> = []
    /// Items asked for again, until they come back whole.
    private var repairing: Set<String> = []

    /// Forgets everything (a reset, or another session watched).
    mutating func reset() {
        self = TimelineAppends()
    }

    /// Takes the items of a batch from the host.
    mutating func note(_ items: [TimelineItem]) {
        for item in items {
            repairing.remove(item.id)
            if known.insert(item.id).inserted {
                ids.append(item.id)
                if ids.count > Self.keptIds { known.remove(ids.removeFirst()) }
            }
            keep(item)
        }
    }

    /// The id that first came in just before `itemId`; nil when there is none or it is not
    /// known (the conversation is then asked for whole).
    func id(before itemId: String) -> String? {
        guard let index = ids.firstIndex(of: itemId), index > 0 else { return nil }
        return ids[index - 1]
    }

    /// `text` added after the first `offset` scalars of the item `itemId`.
    mutating func apply(itemId: String, offset: Int, text: String) -> Outcome {
        guard !repairing.contains(itemId) else { return .ignored }
        guard let base = texts[itemId], base.scalars == offset,
              base.text.utf8.count + text.utf8.count <= Self.maxTextBytes,
              let kind = base.item.kind.replacingText(with: base.text + text)
        else {
            if repairing.count >= Self.keptTexts { repairing = [] }
            repairing.insert(itemId)
            return .mismatch
        }
        let item = TimelineItem(id: itemId, at: base.item.at, kind: kind)
        // Only the new text is counted: a long answer is not counted again at every append.
        keep(item, scalars: base.scalars + text.unicodeScalars.count)
        return .item(item)
    }

    private mutating func keep(_ item: TimelineItem, scalars: Int? = nil) {
        guard let text = item.kind.text else {
            if texts.removeValue(forKey: item.id) != nil { textOrder.removeAll { $0 == item.id } }
            return
        }
        let base = Base(item: item, text: text, scalars: scalars ?? text.unicodeScalars.count)
        if texts.updateValue(base, forKey: item.id) != nil {
            textOrder.removeAll { $0 == item.id }
        }
        textOrder.append(item.id)
        if textOrder.count > Self.keptTexts { texts[textOrder.removeFirst()] = nil }
    }
}

extension TimelineItem.Kind {
    /// The text an append adds to: a message's or a notice's.
    var text: String? {
        switch self {
        case .userMessage(let text), .assistantText(let text), .notice(let text): text
        case .toolCall, .plan, .unknown: nil
        }
    }

    /// The same kind with `text`; nil for a kind without text.
    func replacingText(with text: String) -> TimelineItem.Kind? {
        switch self {
        case .userMessage: .userMessage(text: text)
        case .assistantText: .assistantText(text: text)
        case .notice: .notice(text: text)
        case .toolCall, .plan, .unknown: nil
        }
    }
}
