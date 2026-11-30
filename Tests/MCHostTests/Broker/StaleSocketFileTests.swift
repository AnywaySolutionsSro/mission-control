import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A stale socket file is told from a live broker's even while other tests start children.
@Suite(.realProcesses, .timeLimit(.minutes(1))) struct StaleSocketFileTests {
    static let rounds = 200
    static let spawners = 4

    final class Stop: Sendable {
        private let flag = Atomic(false)
        var isSet: Bool { flag.load(ordering: .relaxed) }
        func set() { flag.store(true, ordering: .relaxed) }
    }

    /// Starts `/usr/bin/true` again and again on `count` threads until `stop` is set.
    static func spawnUntil(_ stop: Stop, threads count: Int, done: DispatchGroup) {
        let spec = TransportSpec(
            executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:],
            workingDirectory: URL(fileURLWithPath: "/"))
        for _ in 0..<count {
            done.enter()
            Thread.detachNewThread {
                defer { done.leave() }
                while !stop.isSet {
                    guard let child = try? Spawn.process(spec) else { continue }
                    for descriptor in [child.stdin, child.stdout, child.stderr] { close(descriptor) }
                    _ = Spawn.reap(child.pid)
                }
            }
        }
    }

    @Test func aStaleSocketFileIsReplacedWhileChildrenStart() throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let stop = Stop()
        let spawning = DispatchGroup()
        Self.spawnUntil(stop, threads: Self.spawners, done: spawning)
        var refused: [Int] = []
        for round in 0..<Self.rounds {
            let path = root.url.appendingPathComponent("s\(round % 8).sock").path
            try leaveStaleSocketFile(at: path)
            do {
                try BrokerServer.removeStale(path)
            } catch {
                refused.append(round)
                unlink(path)
            }
            #expect(!FileManager.default.fileExists(atPath: path))
        }
        stop.set()
        spawning.wait()
        #expect(refused.isEmpty, "\(refused.count) of \(Self.rounds) stale files read as a live broker")
    }
}
