import Foundation

/// Sizes the chunks of a download or an upload so that one takes about `target` on the link.
///
/// A chunk is one line, and a line that has started cannot be overtaken: on a link that
/// carries 100 KB/s a 512 KiB chunk holds every approval and every ping for seven seconds.
/// Chunks start small (the first one must not hold up a slow link either), double while
/// the link takes them quickly, and shrink when it does not. A fast link reaches full-size
/// chunks within six of them.
struct ChunkPacer: Sendable, Equatable {
    static let target: Duration = .milliseconds(250)
    static let startBytes = 16 * 1024
    static let minimumBytes = 16 * 1024

    let maximumBytes: Int
    /// The size of the next chunk.
    private(set) var bytes: Int

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
        bytes = min(Self.startBytes, maximumBytes)
    }

    /// Notes that a chunk of `moved` bytes took `took` from request to answer.
    mutating func record(bytes moved: Int, took: Duration) {
        guard moved > 0 else { return }
        let seconds = max(took / .seconds(1), 0.001)
        let fits = Double(moved) / seconds * (Self.target / .seconds(1))
        let next = Int(min(fits, Double(2 * bytes)))
        bytes = min(max(next, min(Self.minimumBytes, maximumBytes)), maximumBytes)
    }
}
