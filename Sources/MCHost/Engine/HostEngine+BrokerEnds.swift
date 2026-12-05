import Foundation
import MCProtocol

/// Brokers and agents that must go (spec §6a.2): an incompatible broker is drained, a
/// broker without a session is stopped, an agent a dead broker left is reaped, and a
/// session that is ended has its agent stopped with proof, whether a driver holds it or
/// only a broker does.
///
/// Nothing is killed or deleted on a guess: a broker is signalled only while it is the
/// process its `meta.json` names, an agent only while pid, group and start time still
/// match, and a folder is deleted only once its agent is known to be gone.
extension HostEngine {
    static let notStoppedCode = "agent not stopped"
    static let notStoppedNotice = "Octopod could not make sure the agent stopped, so the session was kept. Try again later."
    static let setAsideOfferNotice = "Octopod can't check this session's helper folder and has no record of its agent. End the session again to set it aside: it ends, and the folder waits for you in Housekeeping."
    static let strayGrace: Duration = .seconds(5)
    /// What an attach is given to run: nothing, it runs nothing.
    static let noSpec = TransportSpec(
        executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], environment: [:], workingDirectory: URL(fileURLWithPath: "/"))

    // MARK: Draining

    /// An incompatible broker (`unsupported`, spec §6a.2 step 3): `SIGTERM` by its verified
    /// identity, and once no process holds its folder any more it is read as a dead one.
    /// A broker that is no longer the process its `meta.json` names, or that does not end
    /// within `drainLimit`, is not touched again: the session shows it unreachable.
    func drain(_ scan: BrokerScan) async {
        guard case .incompatible(let sessionId, let meta) = scan, let broker = runtime.broker else { return }
        guard broker.terminate(meta.broker) else {
            log("host: the broker of session \(sessionId) is not the process it says; left alone")
            return await leaveUnreachable(sessionId, notice: Self.unreachableNotice)
        }
        guard await waitUntilFree(sessionId, broker: broker) else {
            log("host: the drained broker of session \(sessionId) did not end in time")
            return await leaveUnreachable(sessionId, notice: Self.unreachableNotice)
        }
        log("host: drained the incompatible broker of session \(sessionId)")
        guard case .dead(_, _, _, let alive)? = await broker.scanSession(sessionId) else {
            return await leaveUnreachable(sessionId, notice: Self.unreachableNotice)
        }
        if let alive, await !reapAgent(of: sessionId, alive) {
            return await leaveUnreachable(sessionId, notice: Self.unreachableNotice)
        }
        if let session = try? session(sessionId) { await collect(session) }
    }

    /// Waits, at most `drainLimit`, until no process holds the session's folder.
    func waitUntilFree(_ sessionId: String, broker: BrokerRuntime) async -> Bool {
        var waited = Duration.zero
        while broker.isHeld(sessionId), waited < broker.drainLimit {
            await broker.sleep(broker.drainPoll)
            waited += broker.drainPoll
        }
        return !broker.isHeld(sessionId)
    }

    // MARK: Stopping a broker no driver holds

    /// A broker whose session is not stored (step 5): stopped (`stopBroker`), and its
    /// folder deleted only then. One that cannot be stopped stays, known to housekeeping.
    func stopStray(_ sessionId: String) async {
        drive.brokerOnly.insert(sessionId)
        guard await stopBroker(sessionId) else { return log("host: the stray broker of \(sessionId) was not proven stopped; kept") }
        drive.brokerOnly.remove(sessionId)
        log("host: stopped the broker of \(sessionId), which has no session")
    }

    /// Attaches to the session's broker for a moment and stops its agent, then deletes the
    /// folder. True only when the stop is proven: `exited` was read and the transport
    /// reports no failure. What `stop()` returns is not proof.
    func stopBroker(_ sessionId: String) async -> Bool {
        guard let broker = runtime.broker else { return false }
        let transport = broker.transport(sessionId, .unknown, .attach, Self.noSpec)
        guard let events = try? transport.start() else {
            log("host: the broker of \(sessionId) could not be attached")
            return false
        }
        let reader = Task { () -> Bool in
            for await event in events { if case .exited = event { return true } }
            return false
        }
        _ = await transport.stop(grace: Self.strayGrace)
        let exited = await reader.value
        let failure = await (transport as? any DurableTransport)?.failure()
        guard exited, failure == nil else { return false }
        _ = await waitUntilFree(sessionId, broker: broker)
        _ = broker.removeFolder(sessionId)
        return true
    }

    /// Stops the agent of a session that no driver of this host holds: one a broker may
    /// still run (an earlier run detached it). True when nothing runs for the session any
    /// more; false while it is unreachable or its broker could not be stopped with proof.
    /// A folder that cannot be trusted is not read: the agent the store recorded is
    /// stopped instead (`reapRecorded`), and the folder is left as it is.
    ///
    /// `ending` is true only for "End session" (`retire`): only it may set an untrusted
    /// session aside (`endUntrusted`).
    func stopColdAgent(of sessionId: String, ending: Bool = false) async -> Bool {
        // A journal being read is never deleted under its collection (Z3 M-1).
        guard await collected(sessionId) else { return false }
        if drive.unreachable.contains(sessionId) {
            // Looked at again first, so an ending needs no Resume: a broker that is found
            // gone is collected, one that runs is stopped below.
            switch await recheckBroker(of: sessionId) {
            case .unreachable: return false
            case .untrusted: return await endUntrusted(sessionId, ending: ending)
            case .collect:
                guard let session = try? session(sessionId) else { return true }
                return await collect(session)
            case .attach, .clear: break
            }
        }
        guard let broker = runtime.broker else { return true }
        switch await broker.scanSession(sessionId) {
        case nil:
            return true
        case .live?, .incompatible?:
            guard await stopBroker(sessionId) else {
                markUnreachable(sessionId)
                return false
            }
            // Stopped with proof: nothing runs for the session any more.
            drive.unreachable.remove(sessionId)
            return true
        case .dead(_, _, _, let alive)?:
            if let alive, await !reapAgent(of: sessionId, alive) {
                markUnreachable(sessionId)
                return false
            }
            _ = broker.removeFolder(sessionId)
            drive.unreachable.remove(sessionId)
            return true
        case .unreachable?:
            markUnreachable(sessionId)
            return false
        case .invalid?:
            markUnreachable(sessionId)
            return await endUntrusted(sessionId, ending: ending)
        }
    }

    /// Ends a session whose broker folder cannot be trusted. With an agent recorded, that
    /// agent is stopped (`reapRecorded`). Without one nothing can prove that none runs.
    ///
    /// Only "End session" (`ending`) goes further: the first end only offers to set the
    /// session aside (`setAsideOfferNotice`, false); the next one sets it aside. A session
    /// that ends either way has its folder, still untrusted, recorded in `set_aside_folders`:
    /// housekeeping lists it for the user to decide (`needsReview`, never automatic). Every
    /// other caller (a restart, a mode switch, a roll-back) neither makes nor takes the offer.
    /// False when the store cannot say or record it.
    func endUntrusted(_ sessionId: String, ending: Bool) async -> Bool {
        let recorded: Bool
        do {
            recorded = try store.recordedProcesses().contains { $0.sessionId == sessionId }
        } catch {
            log("host: reading the recorded agent of session \(sessionId) failed: \(error)")
            return false
        }
        if recorded {
            guard await reapRecorded(of: sessionId) else { return false }
            return ending ? setAside(sessionId) : true
        }
        guard ending else {
            log("host: no agent is recorded for session \(sessionId); only ending it can set it aside")
            return false
        }
        guard drive.setAsideOffered.contains(sessionId) else {
            drive.setAsideOffered.insert(sessionId)
            log("host: no agent is recorded for session \(sessionId); ending it again sets it aside")
            return false
        }
        return setAside(sessionId)
    }

    /// Records the session as set aside: its untrusted folder is left for the user.
    private func setAside(_ sessionId: String) -> Bool {
        do {
            try store.setAside(sessionId: sessionId, at: clock())
        } catch {
            log("host: setting session \(sessionId) aside failed: \(error)")
            return false
        }
        // Its folder is no longer kept from housekeeping: it is listed there, for the user's click.
        drive.brokerOnly.remove(sessionId)
        log("host: session \(sessionId) was set aside; its helper folder is left for the user")
        return true
    }

    /// The notice a session that was not proven stopped gets: the offer to set it aside
    /// when that is what stands, why while `agents` cannot be read, else `notStoppedNotice`.
    func notStoppedNotice(of sessionId: String) -> String {
        if drive.setAsideOffered.contains(sessionId) { return Self.setAsideOfferNotice }
        return drive.agentsUnreadable ? Self.agentsUnreadableNotice : Self.notStoppedNotice
    }

    /// Ends the agent of a session whose broker folder cannot be trusted
    /// (`BrokerScan.invalid`). Nothing in the folder is believed: the agent is the process
    /// the store recorded when it started, killed with its group only while pid, group,
    /// start time and program all still match (`OrphanReaper.reap`), and waited for. True
    /// when the recorded process runs no more; false when none was recorded (an agent the
    /// engine never registered, a launch whose broker is still starting, may run unseen),
    /// when the store cannot be read, or when the process outlives the wait.
    func reapRecorded(of sessionId: String) async -> Bool {
        let recorded: [(sessionId: String, identity: ProcessIdentity, executable: String)]
        do {
            recorded = try store.recordedProcesses().filter { $0.sessionId == sessionId }
        } catch {
            log("host: reading the recorded agent of session \(sessionId) failed: \(error)")
            return false
        }
        guard !recorded.isEmpty else {
            log("host: no agent is recorded for session \(sessionId); its untrusted folder is left as it is")
            return false
        }
        let probe = orphanProbe
        let runs = { recorded.contains { OrphanReaper.matches($0.identity, executable: $0.executable, probe: probe) } }
        OrphanReaper.reap(recorded, probe: probe, log: log)
        if let broker = runtime.broker {
            var waited = Duration.zero
            while runs(), waited < broker.drainLimit {
                await broker.sleep(broker.drainPoll)
                waited += broker.drainPoll
            }
        }
        guard !runs() else {
            log("host: the recorded agent of session \(sessionId) still runs")
            return false
        }
        return true
    }

    // MARK: Reaping

    /// Kills the agent a dead broker left running, by the identity its `meta.json` names,
    /// checked again against the live process (`OrphanReaper.reapAgents`), and waits until
    /// it is gone. True when no process has that identity any more; false while it still
    /// runs (the kill was refused, or it outlived the wait): the caller keeps the session
    /// unreachable and its folder.
    func reapAgent(of sessionId: String, _ identity: ProcessIdentity) async -> Bool {
        OrphanReaper.reapAgents([(sessionId, identity)], probe: orphanProbe, log: log)
        if let broker = runtime.broker {
            var waited = Duration.zero
            while OrphanReaper.matches(identity, probe: orphanProbe), waited < broker.drainLimit {
                await broker.sleep(broker.drainPoll)
                waited += broker.drainPoll
            }
        }
        let gone = !OrphanReaper.matches(identity, probe: orphanProbe)
        if !gone { log("host: the agent a dead broker left for session \(sessionId) still runs") }
        return gone
    }
}
