import Foundation

/// What is on its way to the agent's stdin, in the order the host sent it.
struct BrokerInput {
    enum Item {
        case write(id: UUID, seq: Int64, line: Data)
        case close
    }

    var queue: [Item] = []
    /// The bytes of the queued writes.
    var bytes = 0
    /// The ids of the queued writes: a repeat gets no second answer.
    var queued: Set<UUID> = []
    /// Writes that are journaled but never reached the agent.
    var undelivered: Set<UUID> = []
    /// Nothing more is accepted: the host closed the agent's stdin, or a write failed.
    var closed = false
    /// A write failed: the agent's stdin is gone, so what is still queued is not tried.
    var failed = false
    var draining = false
}

/// The host's side of a broker: attaching, the replay, writes and the other requests.
///
/// Everything the host is sent goes through `BrokerPeer.send`, in the order these methods
/// queue it. Each of them runs without a suspension, so the journal cannot change between
/// the moment a replay is read and the moment the host starts to get live records.
extension AgentBroker {
    /// Answers a connection's first message, and returns what was sent first: `welcome`
    /// (followed by the replay), `busy` or `unsupported`. After the last two the connection
    /// is not attached, and the caller closes it.
    func attach(_ peer: BrokerPeer, hello: HostToBroker) -> BrokerToHost {
        guard case .hello(let protocols, _, let afterSeq) = hello, let version = BrokerProtocol.negotiate(protocols) else {
            return send(.unsupported(protocols: Array(BrokerProtocol.supported)), to: peer)
        }
        if let current = host {
            // A host that is connected and whose process lives keeps the broker.
            guard let pid = current.pid, !isAlive(pid) else { return send(.busy, to: peer) }
            current.close()
        }
        host = peer
        let running = journal.exit == nil
        let welcome = BrokerWelcome(
            protocol: version, build: build, sessionId: arguments.sessionId, agent: running ? agent : nil,
            firstSeq: journal.firstSeq, lastSeq: journal.lastSeq, agentRunning: running)
        peer.send(.welcome(welcome))
        replay(to: peer, after: afterSeq)
        if let degraded { peer.send(.degraded(reason: degraded)) }
        if let exit = journal.exit { peer.send(.exited(exit, seq: journal.lastSeq)) }
        refreshPower()
        return .welcome(welcome)
    }

    /// The connection of `peer` ended. The agent runs on.
    func detach(_ peer: BrokerPeer) {
        guard host?.id == peer.id else { return }
        host = nil
        refreshPower()
    }

    /// Handles one message of the attached host and returns what it was answered at once.
    /// The answer to a write follows later, when the agent has taken the line.
    func handle(_ message: HostToBroker, from peer: BrokerPeer) -> [BrokerToHost] {
        guard host?.id == peer.id else { return [] }
        switch message {
        case .write(let id, let line):
            guard let answer = write(id, line) else { return [] }
            return [send(answer, to: peer)]
        case .checkpoint(let seq):
            _ = journal.checkpoint(through: seq)
        case .pin(let seq):
            journal.pin(through: seq)
        case .closeInput:
            input.closed = true
            enqueue(.close)
        case .stop(let graceMs):
            _ = stop(grace: .milliseconds(graceMs))
        case .ping:
            return [send(.pong, to: peer)]
        // A second hello changes nothing, and a later build's message is not for this one.
        case .hello, .unknown:
            break
        }
        return []
    }

    private func send(_ message: BrokerToHost, to peer: BrokerPeer) -> BrokerToHost {
        peer.send(message)
        return message
    }

    // MARK: - Replay

    /// Sends the kept records after `seq` and the gaps between them, in sequence order.
    ///
    /// A host that names a number this journal has not reached has another journal's numbers:
    /// it gets everything, and sees from `welcome.lastSeq` that it must start over. A journal
    /// that cannot be read is never served: the host gets one gap for all of it.
    private func replay(to peer: BrokerPeer, after seq: Int64?) {
        let after = seq.flatMap { $0 <= journal.lastSeq ? $0 : nil } ?? 0
        // The exit has a number of its own, and is sent as `exited`.
        let through = journal.exit == nil ? journal.lastSeq : journal.lastSeq - 1
        guard let kept = try? journal.records(after: after) else {
            if after < through { peer.send(.gap(from: after + 1, to: through)) }
            return
        }
        var gaps = ArraySlice(kept.gaps)
        for record in kept.records {
            while let gap = gaps.first, gap.lowerBound < record.seq {
                peer.send(.gap(from: gap.lowerBound, to: gap.upperBound))
                gaps = gaps.dropFirst()
            }
            peer.send(.record(record))
        }
        for gap in gaps { peer.send(.gap(from: gap.lowerBound, to: gap.upperBound)) }
    }

    // MARK: - Writes

    /// Journals one line for the agent and queues it. Returns the answer when there is one
    /// already: a repeated id is never journaled or written again, and a line that cannot be
    /// journaled is refused and never written.
    private func write(_ id: UUID, _ line: Data) -> BrokerToHost? {
        if input.undelivered.contains(id) { return .refused(id: id, reason: BrokerRefusal.notDelivered) }
        // Still on its way to the agent: the one answer follows.
        if input.queued.contains(id) { return nil }
        if let seq = journal.contains(writeId: id) { return .written(id: id, seq: seq) }
        if let reason = refusal(of: line) { return .refused(id: id, reason: reason) }
        do {
            let record = try journal.append(.hostToAgent, line: line, id: id)
            input.queued.insert(id)
            input.bytes += line.count
            enqueue(.write(id: id, seq: record.seq, line: line))
            return nil
        } catch {
            return .refused(id: id, reason: BrokerRefusal.reason(error))
        }
    }

    /// Why a line is not even journaled.
    private func refusal(of line: Data) -> String? {
        if line.contains(UInt8(ascii: "\n")) { return BrokerRefusal.invalidLine }
        if input.closed { return BrokerRefusal.inputClosed }
        if input.queue.count >= limits.maxQueuedWrites || input.bytes + line.count > limits.maxQueuedWriteBytes {
            return BrokerRefusal.agentNotReading
        }
        return nil
    }

    private func enqueue(_ item: BrokerInput.Item) {
        input.queue.append(item)
        guard !input.draining else { return }
        input.draining = true
        Task { await self.drainInput() }
    }

    /// Writes what is queued to the agent, one line after the other, and answers each write.
    /// It runs on its own, so a host's `stop` is never held up by an agent that does not read.
    private func drainInput() async {
        while !input.queue.isEmpty {
            guard case .write(let id, let seq, let line) = input.queue.removeFirst() else {
                await transport.closeInput()
                continue
            }
            // After one failed write the agent's stdin is gone. Trying each queued line
            // would cost the transport's wait for every one of them.
            if !input.failed, await !written(line) { input.failed = true }
            input.bytes -= line.count
            input.queued.remove(id)
            guard input.failed else {
                host?.send(.written(id: id, seq: seq))
                continue
            }
            input.closed = true
            input.undelivered.insert(id)
            host?.send(.refused(id: id, reason: BrokerRefusal.notDelivered))
        }
        input.draining = false
    }

    private func written(_ line: Data) async -> Bool {
        (try? await transport.write(line)) != nil
    }
}
