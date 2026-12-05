import Darwin
import Foundation

/// Exports left in a worktree before it is removed. `git worktree remove` deletes files git
/// ignores without asking, and `.octopod` is ignored, so a file there (written by an earlier
/// build, or an agent) would be lost with the worktree. Each one is copied into the project's own
/// `.octopod/exports` (a new file, never replacing one) and only then deleted from the
/// worktree. When that fails, the worktree is kept.
extension SessionExport {
    /// The most names tried for one moved file before the move gives up.
    static let maxRenames = 20

    /// Moves every file in `<worktree>/.octopod/exports` into `<project>/.octopod/exports`.
    /// Returns how many were moved (0 when there is no such folder), or nil when one could
    /// not be moved or something there is not a plain file: then nothing may remove the
    /// worktree.
    static func rescue(
        from worktree: String, into project: String, bytes: (Int32, Data) -> Bool = SessionExport.writeAll,
        list: (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }
    ) -> Int? {
        guard let root = TranscriptTailer.realPath(worktree) else { return 0 }
        let base = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { return 0 }
        defer { close(base) }
        // A missing folder, a file or a link where it would be: no export is in there.
        let octopod = existing(folder, in: base)
        guard octopod >= 0 else { return octopod == absent ? 0 : nil }
        defer { close(octopod) }
        let source = existing(subfolder, in: octopod)
        guard source >= 0 else { return source == absent ? 0 : nil }
        defer { close(source) }
        guard let names = list(root + "/" + folder + "/" + subfolder) else { return nil }
        guard !names.isEmpty else { return 0 }
        guard let target = exportsFolder(of: project) else { return nil }
        defer { close(target) }
        for name in names.sorted() {
            guard move(name, from: source, to: target, bytes: bytes) else { return nil }
        }
        return names.count
    }

    /// What `existing` gives when nothing, or no folder, is there.
    private static let absent: Int32 = -2

    /// The folder `name` in `parent`; `absent` when there is none (a missing name, a file or
    /// a link), -1 when it cannot be opened.
    private static func existing(_ name: String, in parent: Int32) -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd < 0 else { return fd }
        return [ENOENT, ENOTDIR, ELOOP].contains(errno) ? absent : -1
    }

    /// One plain file: copied to a new file in `target`, then deleted from `source`.
    private static func move(_ name: String, from source: Int32, to target: Int32, bytes: (Int32, Data) -> Bool) -> Bool {
        let input = openat(source, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? FileHandle(fileDescriptor: input, closeOnDealloc: false).readToEnd() ?? Data(),
              let (output, placed) = newFile(for: name, in: target)
        else { return false }
        defer { close(output) }
        // The copy and its name are on disk before the original goes: a power cut between the
        // two leaves the copy, never neither.
        guard bytes(output, data), fsync(output) == 0, fsync(target) == 0 else {
            unlinkat(target, placed, 0)
            return false
        }
        // (A copy that is already safe makes a failed delete harmless: the worktree stays.)
        return unlinkat(source, name, 0) == 0
    }

    /// A new file named `name`, or `<name>-2`, `-3`… when that is taken.
    private static func newFile(for name: String, in folder: Int32) -> (Int32, String)? {
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension.isEmpty ? "" : "." + (name as NSString).pathExtension
        for number in 1...maxRenames {
            let candidate = number == 1 ? name : stem + "-\(number)" + suffix
            let fd = openat(folder, candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if fd >= 0 { return (fd, candidate) }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }
}
