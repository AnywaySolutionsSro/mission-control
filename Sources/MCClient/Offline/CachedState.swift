import Foundation
import MCProtocol

/// What the laptop keeps of the Studio's state for reading while offline: sessions, the
/// decisions waiting then, the latest resolved ones, and the conversations of the most
/// recently viewed sessions.
public struct CachedState: Codable, Sendable, Equatable {
    /// Bumped when the shape changes; an older file is then discarded, never misread.
    public static let formatVersion = 1

    public let formatVersion: Int
    public let savedAt: Date
    /// The Studio this came from (`user@host`); another Studio's cache is never shown.
    public let host: String
    public let sessions: [SessionInfo]
    public let pending: [DecisionRecord]
    public let resolved: [DecisionRecord]
    /// Most recently viewed first.
    public let timelines: [CachedTimeline]
    /// The composer drafts of sessions listed in `sessions`, at most `CachedDraft.maxCount`.
    /// Absent in a file written before drafts were kept.
    public let drafts: [CachedDraft]?

    public init(
        savedAt: Date,
        host: String,
        sessions: [SessionInfo],
        pending: [DecisionRecord],
        resolved: [DecisionRecord],
        timelines: [CachedTimeline],
        drafts: [CachedDraft]? = nil
    ) {
        formatVersion = Self.formatVersion
        self.savedAt = savedAt
        self.host = host
        self.sessions = sessions
        self.pending = pending
        self.resolved = resolved
        self.timelines = timelines
        self.drafts = drafts
    }

    /// The same state with fewer timelines or resolved decisions (see `OfflineCache.encode`).
    func with(resolved: [DecisionRecord]? = nil, timelines: [CachedTimeline]) -> CachedState {
        CachedState(
            savedAt: savedAt, host: host, sessions: sessions, pending: pending,
            resolved: resolved ?? self.resolved, timelines: timelines, drafts: drafts
        )
    }
}

/// One session's unsent composer draft, kept across a restart of the app. Read back as
/// untrusted: the app checks every field before it shows it (`AppModel+DraftCache`).
public struct CachedDraft: Codable, Sendable, Equatable {
    /// Drafts kept at most.
    public static let maxCount = 32
    /// UTF-8 bytes of one draft's text at most; a longer draft is not kept.
    public static let maxTextBytes = 65_536

    public let sessionId: String
    public let text: String
    /// The caret or selection, UTF-16 offsets.
    public let selectionStart: Int
    public let selectionEnd: Int
    public let mentions: [Mention]

    public init(sessionId: String, text: String, selectionStart: Int, selectionEnd: Int, mentions: [Mention]) {
        self.sessionId = sessionId
        self.text = text
        self.selectionStart = selectionStart
        self.selectionEnd = selectionEnd
        self.mentions = mentions
    }
}

public struct CachedTimeline: Codable, Sendable, Equatable {
    public let sessionId: String
    public let items: [TimelineItem]
    public let viewedAt: Date

    public init(sessionId: String, items: [TimelineItem], viewedAt: Date) {
        self.sessionId = sessionId
        self.items = items
        self.viewedAt = viewedAt
    }
}

/// Keeps the conversations the host streams (`ServerMessage.timeline`) for the last
/// `capacity` sessions viewed, each cut to its newest `maxItems`, ready for the cache.
public struct TimelineRecorder: Sendable, Equatable {
    public static let capacity = 10
    public static let maxItems = 500

    /// Most recently viewed first.
    public private(set) var timelines: [CachedTimeline] = []

    public init(timelines: [CachedTimeline] = []) {
        self.timelines = Array(timelines.prefix(Self.capacity))
    }

    /// The recorder after `message`; anything but a timeline leaves it as it was.
    public func applying(_ message: ServerMessage, at date: Date) -> TimelineRecorder {
        var next = self
        next.apply(message, at: date)
        return next
    }

    /// Records `message` in place; anything but a timeline changes nothing. A streamed
    /// reply sends a message for every few words: the work is linear in the session's kept
    /// items, and no other session's timeline is copied.
    public mutating func apply(_ message: ServerMessage, at date: Date) {
        guard case .timeline(let sessionId, let items, let reset) = message else { return }
        let place = timelines.firstIndex { $0.sessionId == sessionId }
        let previous = reset ? [] : (place.map { timelines[$0].items } ?? [])
        let merged = Self.merge(previous, items)
        let updated = CachedTimeline(sessionId: sessionId, items: Array(merged.suffix(Self.maxItems)), viewedAt: date)
        if let place {
            timelines.remove(at: place)
        }
        timelines.insert(updated, at: 0)
        if timelines.count > Self.capacity {
            timelines.removeLast(timelines.count - Self.capacity)
        }
    }

    /// `items` appended to `existing`, an item with a known id replacing the earlier one in
    /// place. Linear: the places are looked up by id, not searched.
    static func merge(_ existing: [TimelineItem], _ items: [TimelineItem]) -> [TimelineItem] {
        var result = existing
        var places = Dictionary(result.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items {
            if let index = places[item.id] {
                result[index] = item
            } else {
                places[item.id] = result.count
                result.append(item)
            }
        }
        return result
    }
}
