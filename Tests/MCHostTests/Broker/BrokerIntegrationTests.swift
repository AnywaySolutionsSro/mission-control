import Darwin
import Foundation
import Testing
@testable import MCHost

/// The whole broker in this process: `BrokerMain` on a temporary data root, a real Unix
/// socket, the real journal and a real `/bin/sh` agent through `SubprocessTransport`.
@Suite(.timeLimit(.minutes(3))) struct BrokerIntegrationTests {
    private static let echo = #"while read l; do echo "got $l"; done"#

    /// The real system, apart from the environment, the power assertion and the signal.
    private func system(_ f: MainFixture) -> BrokerSystem {
        var system = BrokerSystem.live
        system.environment = f.system.environment
        system.power = f.power
        system.onTerminate = f.system.onTerminate
        return system
    }

    /// Connects as a host, as often as it takes: the socket appears a moment after the
    /// start, and a broker says `busy` until it has seen the host before leave.
    private func attach(_ f: MainFixture, afterSeq: Int64?) async throws -> (client: BrokerClient, welcome: BrokerWelcome) {
        for _ in 0..<500 {
            if let client = try? BrokerClient(path: f.socket), case .welcome(let welcome)? = try await client.hello(afterSeq: afterSeq) {
                return (client, welcome)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AttachRefused(reply: .busy)
    }

    private func line(_ text: String) -> Data { Data(text.utf8) }

    @Test func theRealThingSurvivesItsParentsSocketClosing() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        let running = f.run(f.arguments(["-c", Self.echo]), system: system(f))

        // Host A attaches, writes and reads the answer, then its socket closes.
        let (first, welcomed) = try await attach(f, afterSeq: nil)
        #expect(welcomed.agentRunning)
        #expect(welcomed.lastSeq == 0)
        let agent = try #require(welcomed.agent)
        let one = UUID()
        try first.send(.write(id: one, line: line("1")))
        let answered = await first.next(2)
        #expect(answered.contains(.written(id: one, seq: 1)))
        #expect(answered.compactMap(\.record).map(\.line) == [line("got 1")])
        first.channel.close()

        // The agent is still the same process, and it still answers.
        #expect(kill(agent.pid, 0) == 0)
        let (second, again) = try await attach(f, afterSeq: 2)
        #expect(again.agent == agent)
        #expect(again.lastSeq == 2)
        let two = UUID()
        try second.send(.write(id: two, line: line("2")))
        let next = await second.next(2)
        #expect(next.contains(.written(id: two, seq: 3)))
        #expect(next.compactMap(\.record).map(\.seq) == [4])
        #expect(next.compactMap(\.record).map(\.line) == [line("got 2")])
        second.channel.close()

        // A host that lost everything gets all of it back, in order, once.
        let (third, _) = try await attach(f, afterSeq: nil)
        let replay = await third.next(4).compactMap(\.record)
        #expect(replay.map(\.seq) == [1, 2, 3, 4])
        #expect(replay.map(\.direction) == [.hostToAgent, .agentToHost, .hostToAgent, .agentToHost])
        #expect(replay.map(\.id) == [one, nil, two, nil])

        // Closing its input ends the agent; the broker says so, removes its socket and leaves.
        try third.send(.closeInput)
        #expect(await third.next() == .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""), seq: 5))
        #expect(await running.value == BrokerStatus.ok)
        #expect(!FileManager.default.fileExists(atPath: f.socket))
        #expect(f.meta?.final == true)
        #expect(f.meta?.agent == agent)
        #expect(f.meta?.agentExecutable == "/bin/sh")
        #expect(await eventually { kill(agent.pid, 0) != 0 })
    }

    @Test func anInheritedApiKeyNeverReachesTheAgent() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        #expect(await f.run(f.arguments(["-c", "env"]), system: system(f)).value == BrokerStatus.ok)
        let journal = try #require(JournalReader.read(directory: f.folder, limits: .init()))
        let environment = Set(journal.records.map { String(decoding: $0.line, as: UTF8.self) })
        #expect(environment.contains("CLAUDE_CONFIG_DIR=/Users/someone/.claude-work"))
        #expect(environment.contains("HOME=/Users/someone"))
        #expect(!environment.contains { $0.hasPrefix("ANTHROPIC") || $0.hasPrefix("OPENAI") || $0.hasPrefix("MC_") || $0.hasPrefix("CLAUDECODE") })
        #expect(!environment.contains { $0.contains("secret") })
        #expect(journal.exit?.status == 0)
    }

    @Test func aSecondBrokerForTheSameSessionIsRefusedAndTheFirstGoesOn() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        let running = f.run(f.arguments(["-c", Self.echo]), system: system(f))
        let (client, welcome) = try await attach(f, afterSeq: nil)
        #expect(await f.run(f.arguments(["-c", "echo intruder"]), system: system(f)).value == BrokerStatus.busy)
        let id = UUID()
        try client.send(.write(id: id, line: line("still here")))
        #expect(await client.next(2).compactMap(\.record).map(\.line) == [line("got still here")])
        #expect(JournalReader.read(directory: f.folder, limits: .init())?.records.contains { $0.line == line("intruder") } == false)

        // A stop from the host ends the agent's whole group.
        try client.send(.stop(graceMs: 50))
        var last: BrokerToHost?
        while let message = await client.next() { last = message }
        #expect(last?.isExit == true)
        #expect(await running.value == BrokerStatus.ok)
        #expect(JournalReader.read(directory: f.folder, limits: .init())?.exit?.reason == .requested)
        #expect(await eventually { kill(try! #require(welcome.agent).pid, 0) != 0 })
    }

    @Test func anAgentThatIsNotAProgramEndsTheBrokerWithAJournalThatSaysSo() async throws {
        let f = try MainFixture()
        defer { f.cleanUp() }
        #expect(await f.run(f.arguments(agent: "/nonexistent/agent"), system: system(f)).value == BrokerStatus.agentFailed)
        #expect(JournalReader.read(directory: f.folder, limits: .init())?.exit?.reason == .crashed)
        #expect(f.meta?.final == true)
        #expect(!FileManager.default.fileExists(atPath: f.socket))
    }
}

extension BrokerToHost {
    var record: JournalRecord? {
        if case .record(let record) = self { return record }
        return nil
    }
}
