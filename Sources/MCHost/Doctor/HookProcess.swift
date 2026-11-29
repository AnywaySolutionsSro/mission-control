import Darwin
import Foundation
import Synchronization

/// The real `HookProcessRunning`: the hook's shell as the leader of a new process group
/// (`Spawn.process`, nothing inherited but the call's environment and descriptors 0–2), in
/// the call's folder. The sample is written to its stdin, which is then closed. At the
/// timeout the whole group gets SIGKILL; when the leader exits, whatever it left in its
/// group is killed too. Each stream keeps its first `maxOutputBytes`; the rest is read and
/// dropped, so the hook never blocks on a full pipe.
struct SpawnedHookProcess: HookProcessRunning {
    /// How long the readers may go on after the group is gone (a descendant that left the
    /// group may hold a pipe).
    static let readerGrace: DispatchTimeInterval = .seconds(2)

    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput {
        let spec = TransportSpec(executable: call.executable, arguments: call.args, environment: call.environment, workingDirectory: call.cwd)
        guard let child = try? Spawn.process(spec) else {
            return HookProcessOutput(status: nil, timedOut: false, stdout: Data(), stderr: Data())
        }
        Self.feed(call.stdin, to: child.stdin)
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: Self.collect(child, timeout: timeout, limit: maxOutputBytes))
            }
        }
    }

    /// Writes what fits without waiting (a sample is at most a few KiB, a pipe holds 16 KiB or
    /// more), then closes the pipe so the hook sees the end of its input.
    static func feed(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Spawn.retrying { write(descriptor, bytes.baseAddress! + offset, bytes.count - offset) }
                guard written > 0 else { break }
                offset += written
            }
        }
        close(descriptor)
    }

    private static func collect(_ child: Spawn.Child, timeout: Duration, limit: Int) -> HookProcessOutput {
        let group = GroupKiller(pid: child.pid)
        let deadline = DispatchWorkItem { group.kill(timedOut: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds(timeout), execute: deadline)
        let readers = DispatchGroup()
        let boxes = [KeptBytes(limit: limit), KeptBytes(limit: limit)]
        for (descriptor, box) in zip([child.stdout, child.stderr], boxes) {
            readers.enter()
            Thread.detachNewThread {
                defer { close(descriptor); readers.leave() }
                box.drain(descriptor)
            }
        }
        let exited = Spawn.awaitExit(child.pid)
        deadline.cancel()
        group.finish(killing: exited)
        _ = readers.wait(timeout: .now() + readerGrace)
        let status = Spawn.reap(child.pid).map(CheckProcessRunner.exitStatus)
        let timedOut = group.timedOut
        return HookProcessOutput(status: timedOut ? nil : status, timedOut: timedOut, stdout: boxes[0].value, stderr: boxes[1].value)
    }

    static func seconds(_ duration: Duration) -> Double {
        let (whole, fraction) = duration.components
        return Double(whole) + Double(fraction) / 1e18
    }
}

/// Kills one hook's process group, at most until its leader has exited and been marked so:
/// no signal can reach a later group that reused the id.
private final class GroupKiller: Sendable {
    private let pid: pid_t
    private let state = Mutex<(exited: Bool, timedOut: Bool)>((false, false))

    init(pid: pid_t) {
        self.pid = pid
    }

    var timedOut: Bool { state.withLock { $0.timedOut } }

    func kill(timedOut: Bool) {
        state.withLock { current in
            guard !current.exited else { return }
            current.timedOut = current.timedOut || timedOut
            killpg(pid, SIGKILL)
        }
    }

    /// The leader exited (`killing`: it can be waited for, so its id is still ours): what it
    /// left in its group is killed now. From here on nothing is signalled.
    func finish(killing: Bool) {
        state.withLock { current in
            current.exited = true
            if killing { killpg(pid, SIGKILL) }
        }
    }
}

/// One pipe read to its end: the first `limit` bytes kept, the rest dropped.
private final class KeptBytes: Sendable {
    private let limit: Int
    private let data = Mutex(Data())

    init(limit: Int) {
        self.limit = limit
    }

    var value: Data { data.withLock { $0 } }

    func drain(_ descriptor: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = Spawn.retrying { read(descriptor, &buffer, buffer.count) }
            guard count > 0 else { return }
            data.withLock { kept in
                kept.append(contentsOf: buffer[..<min(count, max(limit - kept.count, 0))])
            }
        }
    }
}
