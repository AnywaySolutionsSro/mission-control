import Darwin
import Foundation
import Testing
@testable import MCHost

/// Polls once, returning the outcome and what was handed out ("RESET" for a reset).
private func poll(_ tailer: inout TranscriptTailer) -> (TranscriptTailer.Outcome, [String]) {
    var events: [String] = []
    let outcome = tailer.poll { event in
        switch event {
        case .reset: events.append("RESET")
        case .line(let line): events.append(String(line))
        }
    }
    return (outcome, events)
}

private func withDir(_ body: (TranscriptDir) throws -> Void) throws {
    let dir = try TranscriptDir()
    defer { dir.cleanup() }
    try body(dir)
}

@Suite struct TranscriptTailerTests {
    @Test func skippingToTheEndReadsOnlyWhatComesAfter() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            try dir.append("a 1\nb ")
            #expect(tailer.skipToEnd() == .read(more: false))
            try dir.append("c 3\n")
            #expect(poll(&tailer) == (.read(more: false), ["c 3"]))
        }
    }

    @Test func skippingAReplacedFileSkipsTheNewOne() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            try dir.append("a 1\n")
            _ = poll(&tailer)
            try FileManager.default.removeItem(at: dir.transcript)
            try dir.append("b 2\n")
            #expect(tailer.skipToEnd() == .read(more: false))
            try dir.append("c 3\n")
            #expect(poll(&tailer) == (.read(more: false), ["c 3"]))
        }
    }

    @Test func skippingAnAbsentFileLeavesItToBeReadFromTheStart() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            #expect(tailer.skipToEnd() == .absent)
            try dir.append("a 1\n")
            #expect(poll(&tailer) == (.read(more: false), ["a 1"]))
        }
    }

    @Test func aFileThatAppearsLateIsReadFromTheStart() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            #expect(poll(&tailer) == (.absent, []))
            try dir.append("a 1\nb 2\n")
            #expect(poll(&tailer) == (.read(more: false), ["a 1", "b 2"]))
            #expect(poll(&tailer) == (.read(more: false), []))
        }
    }

    @Test func partialLinesWaitForTheirNewline() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            try dir.append("a 1\nb ")
            #expect(poll(&tailer).1 == ["a 1"])
            try dir.append("2")
            #expect(poll(&tailer).1 == [])
            try dir.append("\nc 3\n\n")
            #expect(poll(&tailer).1 == ["b 2", "c 3"])
            #expect(tailer.offset == 13)
        }
    }

    @Test func aMissingDirectoryOrRootIsAbsent() throws {
        try withDir { dir in
            var missingParent = TranscriptTailer(
                path: dir.root.appendingPathComponent("nope/x.jsonl").path, allowedRoot: dir.root.path)
            #expect(poll(&missingParent).0 == .absent)
            var missingRoot = TranscriptTailer(
                path: dir.transcript.path, allowedRoot: dir.base.appendingPathComponent("gone").path)
            #expect(poll(&missingRoot).0 == .absent)
        }
    }

    @Test func aSymlinkedTranscriptIsRefused() throws {
        try withDir { dir in
            let target = dir.base.appendingPathComponent("secret.jsonl")
            try dir.append("a 1\n", to: target)
            try FileManager.default.createSymbolicLink(at: dir.transcript, withDestinationURL: target)
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            #expect(poll(&tailer) == (.refused, []))
        }
    }

    @Test func aDirectoryOutsideTheRootIsRefused() throws {
        try withDir { dir in
            let outside = dir.base.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try dir.append("a 1\n", to: outside.appendingPathComponent("t.jsonl"))
            let link = dir.root.appendingPathComponent("linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            var tailer = TranscriptTailer(path: link.appendingPathComponent("t.jsonl").path, allowedRoot: dir.root.path)
            #expect(poll(&tailer) == (.refused, []))
        }
    }

    @Test func somethingOtherThanAFileIsRefused() throws {
        try withDir { dir in
            try FileManager.default.createDirectory(at: dir.transcript, withIntermediateDirectories: true)
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            #expect(poll(&tailer) == (.refused, []))
        }
    }

    @Test func anUnreadableFileIsAbsent() throws {
        try withDir { dir in
            try dir.append("a 1\n")
            chmod(dir.transcript.path, 0)
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            #expect(poll(&tailer).0 == .absent)
        }
    }

    @Test func truncationRestartsFromTheStart() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            try dir.append("a 1\nb 2\n")
            _ = poll(&tailer)
            try Data("c 3\n".utf8).write(to: dir.transcript)
            #expect(FileManager.default.fileExists(atPath: dir.transcript.path))
            // Same inode, now shorter than the offset.
            #expect(poll(&tailer).1 == ["RESET", "c 3"])
        }
    }

    @Test func aReplacedFileRestartsFromTheStart() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            try dir.append("a 1\npartial")
            _ = poll(&tailer)
            let replacement = dir.project.appendingPathComponent("next.tmp")
            try dir.append("x 1\ny 2\nz 3 is longer\n", to: replacement)
            #expect(rename(replacement.path, dir.transcript.path) == 0)
            #expect(poll(&tailer).1 == ["RESET", "x 1", "y 2", "z 3 is longer"])
        }
    }

    @Test func aHugeLineIsSkippedWithoutBuffering() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path, maxLineBytes: 10)
            try dir.append("a 1\n" + String(repeating: "h", count: 8))
            #expect(poll(&tailer).1 == ["a 1"])
            try dir.append(String(repeating: "h", count: 30))
            #expect(poll(&tailer).1 == [])
            try dir.append(String(repeating: "h", count: 5) + "\nb 2\n0123456789\n")
            #expect(poll(&tailer).1 == ["b 2", "0123456789"])
        }
    }

    @Test func invalidUTF8LinesAreSkipped() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            var bytes = Data("a 1\n".utf8)
            bytes.append(contentsOf: [0x62, 0xFF, 0xFE, 0x0A])
            bytes.append(Data("c 3\n".utf8))
            try bytes.write(to: dir.transcript)
            #expect(poll(&tailer).1 == ["a 1", "c 3"])
        }
    }

    @Test func eachPollReadsAtMostTheBudget() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path, readBudget: 4)
            try dir.append("abcdef 1\ng 2\n")
            #expect(poll(&tailer) == (.read(more: true), []))
            #expect(poll(&tailer) == (.read(more: true), []))
            #expect(poll(&tailer) == (.read(more: true), ["abcdef 1"]))
            #expect(poll(&tailer) == (.read(more: false), ["g 2"]))
        }
    }

    @Test func linesSpanningChunksAreJoined() throws {
        try withDir { dir in
            var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
            let long = String(repeating: "q", count: TranscriptTailer.chunkBytes + 10)
            try dir.append("a \(long)\nb 2\n")
            #expect(poll(&tailer).1 == ["a \(long)", "b 2"])
        }
    }
}

@Suite struct ClaudeTranscriptPathTests {
    private let id = "0f8fad5b-d9cb-469f-a165-70867728950e"

    @Test func everyCharacterButLettersAndDigitsBecomesADash() throws {
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-cp-" + UUID().uuidString.prefix(8))
        let cwd = base.appendingPathComponent("My Proj_v1.2 ü")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let url = try #require(ClaudeTranscriptPath.resolve(cwd: cwd.path, sessionId: id, home: "/Users/me"))
        let expected = cwd.path.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        #expect(url.path == "/Users/me/.claude/projects/\(expected)/\(id).jsonl")
        #expect(url.path.contains("-My-Proj-v1-2-"))
    }

    @Test func theRealPathIsUsed() throws {
        // /tmp is a symlink to /private/tmp on macOS.
        let url = try #require(ClaudeTranscriptPath.resolve(cwd: "/tmp", sessionId: id, home: "/h"))
        #expect(url.path == "/h/.claude/projects/-private-tmp/\(id).jsonl")
        let missing = try #require(ClaudeTranscriptPath.resolve(cwd: "/no/such/dir", sessionId: id, home: "/h"))
        #expect(missing.path == "/h/.claude/projects/-no-such-dir/\(id).jsonl")
    }

    @Test func noPathForANonUUIDOrAShortenedName() {
        #expect(ClaudeTranscriptPath.resolve(cwd: "/tmp", sessionId: "s-1", home: "/h") == nil)
        #expect(ClaudeTranscriptPath.resolve(cwd: "/" + String(repeating: "a", count: 200), sessionId: id, home: "/h") == nil)
        #expect(ClaudeTranscriptPath.resolve(cwd: "/" + String(repeating: "a", count: 199), sessionId: id, home: "/h") != nil)
    }

    @Test func movedPathsMustBeATranscriptDirectlyInAProject() {
        let root = URL(fileURLWithPath: "/Users/me/.claude/projects")
        #expect(ClaudeTranscriptPath.validate("/Users/me/.claude/projects/-x/\(id).jsonl", root: root)?.path
            == "/Users/me/.claude/projects/-x/\(id).jsonl")
        let bad = [
            "/Users/me/.claude/projects/\(id).jsonl",
            "/Users/me/.claude/projects/-x/sub/\(id).jsonl",
            "/Users/me/.claude/other/-x/\(id).jsonl",
            "/Users/me/.claude/projects/../\(id).jsonl",
            "/Users/me/.claude/projects/./\(id).jsonl",
            "/Users/me/.claude/projects//\(id).jsonl",
            "/Users/me/.claude/projects/-x/\(id).json",
            "/Users/me/.claude/projects/-x/not-a-uuid.jsonl",
            "/Users/me/.claude/projects/-x\u{0}/\(id).jsonl",
            "/Users/me/.claude/projects/" + String(repeating: "a", count: 1_100) + "/\(id).jsonl",
            "relative/\(id).jsonl",
        ]
        for path in bad {
            #expect(ClaudeTranscriptPath.validate(path, root: root) == nil, "\(path)")
        }
    }

    @Test func theAllowedRootIsUnderHome() {
        #expect(ClaudeTranscriptPath.allowedRoot(home: "/Users/me").path == "/Users/me/.claude/projects")
    }
}
