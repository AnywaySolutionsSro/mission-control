import Foundation
import Testing
@testable import MCProtocol

@Suite struct HousekeepingProtocolTests {
    static let item = HousekeepingItem(
        kind: .worktree, path: "/Users/me/code/app/wt", bytes: 4_600_000_000, isSafe: true, isAutomatic: true, note: "clean")
    static let result = HousekeepingResult(
        at: Date(timeIntervalSince1970: 10), automatic: false, freedBytes: 5, cleaned: ["/a"], failed: ["/b: busy"])

    @Test func housekeepingRoundTripsAndNewerKindsStayReadable() throws {
        let other = HousekeepingItem(kind: .buildFolder, path: "/p/.build", bytes: 7, isSafe: false, isAutomatic: false, note: "no")
        let report = HousekeepingReport(
            scannedAt: Date(timeIntervalSince1970: 20), volumeTotalBytes: 100, volumeFreeBytes: nil, items: [Self.item, other],
            totals: [HousekeepingTotal(label: "Transcripts", path: "/t", bytes: 9)], isComplete: false, lastCleanup: Self.result)
        #expect(report.reclaimableBytes == 4_600_000_000)
        #expect(Self.item.id == "worktree:/Users/me/code/app/wt")
        let answers: [ServerMessage] = [.housekeeping(report), .housekeepingResult(Self.result)]
        for answer in answers {
            #expect(try LineCodec.decode(ServerMessage.self, from: try LineCodec.encode(answer).dropLast()) == answer)
        }
        let requests: [ClientMessage] = [.scanLeftovers, .cleanUpLeftovers(ids: [Self.item.id])]
        for request in requests {
            #expect(try LineCodec.decode(ClientMessage.self, from: try LineCodec.encode(request).dropLast()) == request)
        }
        let action = ThreadAction.cleanUp(items: [Self.item])
        #expect(try JSONDecoder().decode(ThreadAction.self, from: try JSONEncoder().encode(action)) == action)
        // A kind a newer host invents is shown, and never one this client would clean.
        var object = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(Self.item))
        object["kind"] = .string("dockerImage")
        #expect(try JSONDecoder().decode(HousekeepingItem.self, from: try JSONEncoder().encode(object)).kind == .unknown)
    }

    @Test func sizesReadTheSameEverywhere() {
        #expect(HousekeepingFormat.bytes(267_000_000_000) == "267.0 GB")
        #expect(HousekeepingFormat.bytes(4_560_000_000) == "4.6 GB")
        #expect(HousekeepingFormat.bytes(320_400_000) == "320 MB")
        #expect(HousekeepingFormat.bytes(12_000) == "12 KB")
        #expect(HousekeepingFormat.bytes(0) == "0 KB" && HousekeepingFormat.bytes(-5) == "0 KB")
    }
}
