import Foundation
import MCClient
import MCProtocol

/// Keeps the laptop's offline cache of one Studio: shows it before the link is up, records
/// the conversations the host streams, and saves the state on screen (composer drafts
/// included) when the link drops, every `saveInterval` while anything changed, and when the
/// role stops.
@MainActor
public final class OfflineCacheKeeper {
    public static let defaultSaveInterval: Duration = .seconds(30)

    private let store: OfflineCacheStore
    private let host: String
    private let saveInterval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var recorder = TimelineRecorder()
    private var dirty = false
    /// The drafts in the last state saved or read: a changed draft is a reason to save.
    private var savedDrafts: [CachedDraft] = []

    public init(
        store: OfflineCacheStore,
        host: String,
        saveInterval: Duration = defaultSaveInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.host = host
        self.saveInterval = saveInterval
        self.sleep = sleep
    }

    /// Shows the cached state, if any, until the host answers.
    func restore(into model: AppModel) async {
        guard let cached = await store.load(host: host) else { return }
        recorder = TimelineRecorder(timelines: cached.timelines)
        model.restore(cached)
        savedDrafts = model.cachedDrafts()
    }

    /// Notes a message from the host (timelines are recorded).
    func record(_ message: ServerMessage, at date: Date) {
        recorder = recorder.applying(message, at: date)
        dirty = true
    }

    /// Saves now when anything changed since the last save, a draft included.
    func save(_ model: AppModel) async {
        let drafts = model.cachedDrafts()
        guard dirty || drafts != savedDrafts else { return }
        dirty = false
        savedDrafts = drafts
        await store.save(model.cacheState(host: host, timelines: recorder.timelines))
    }

    /// Saves every `saveInterval` until cancelled.
    func run(_ model: AppModel) async {
        while (try? await sleep(saveInterval)) != nil {
            await save(model)
        }
    }
}
