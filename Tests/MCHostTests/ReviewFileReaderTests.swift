import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The file viewer's reads: path rules, symlink escapes, sensitive files, types and bounds.
@Suite struct ReviewFileReaderTests {
    struct Tree {
        let base: URL
        var root: URL { base.appendingPathComponent("project") }
        var outside: URL { base.appendingPathComponent("outside") }
        let home: URL

        init() throws {
            base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-read-" + UUID().uuidString.prefix(8))
            home = base.appendingPathComponent("home")
            for dir in [base.appendingPathComponent("project"), base.appendingPathComponent("outside"), home.appendingPathComponent(".ssh")] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }

        func write(_ path: String, _ data: Data, in dir: URL? = nil) throws {
            let url = (dir ?? root).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        func link(_ path: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(path).path, withDestinationPath: target)
        }

        var reader: ReviewFileReader { ReviewFileReader(home: home.path) }

        func read(_ path: String, maxBytes: Int = ReviewLimits.maxFileBytes) -> ReviewFileReader.Outcome {
            reader.read(root: root, path: path, maxBytes: maxBytes)
        }

        func remove() {
            try? FileManager.default.removeItem(at: base)
        }
    }

    func withTree(_ body: (Tree) throws -> Void) throws {
        let tree = try Tree()
        defer { tree.remove() }
        try body(tree)
    }

    @Test func readsTextLines() throws {
        try withTree { tree in
            try tree.write("src/a.swift", Data("one\r\ntwo\n\nthree\n".utf8))
            #expect(tree.read("src/a.swift") == .text(lines: ["one", "two", "", "three"], byteSize: 16))
            try tree.write("noeol.txt", Data("x".utf8))
            #expect(tree.read("noeol.txt") == .text(lines: ["x"], byteSize: 1))
            try tree.write("empty.txt", Data())
            #expect(tree.read("empty.txt") == .text(lines: [], byteSize: 0))
        }
    }

    @Test func pathValidation() {
        for bad in ["", "/etc/passwd", "~/x", "../x", "a/../../x", "a\0b", String(repeating: "a", count: ReviewLimits.maxPathBytes + 1)] {
            #expect(!ReviewFileReader.isValid(bad), "\(bad)")
        }
        for good in ["a", "a/b.c", "..hidden", "a/..b", "new\nline"] {
            #expect(ReviewFileReader.isValid(good), "\(good)")
        }
    }

    @Test func invalidPathsAreRefused() throws {
        try withTree { tree in
            #expect(tree.read("../outside/x") == .refused(ReviewFileReader.invalidPath, byteSize: 0))
            #expect(tree.read("missing.txt") == .refused(ReviewFileReader.notFound, byteSize: 0))
        }
    }

    @Test func sensitiveNames() {
        let sensitive = [
            ".env", ".env.local", "config/.ENV.production", ".git/config", "a/.git/HEAD", ".ssh/id", "id_rsa", "keys/server.pem",
            "cert.P12", ".npmrc", "secrets.yaml", "x/.aws/credentials", "deploy.key",
            // W4-SEC2: the shared list (`SensitiveNames`) also holds every `id_` name, as the supervisor's did.
            "id_rsa.pub",
        ]
        for path in sensitive {
            #expect(ReviewFileReader.isSensitive(path), "\(path)")
        }
        for path in [".env.example", "README.md", "keyboard.swift", "env.swift", "pem", "", "src/key"] {
            #expect(!ReviewFileReader.isSensitive(path), "\(path)")
        }
    }

    @Test func sensitiveFilesAreRefusedAlsoThroughSymlinks() throws {
        try withTree { tree in
            try tree.write(".env", Data("S=1\n".utf8))
            try tree.link("innocent.txt", to: ".env")
            try tree.write("id", Data("key".utf8), in: tree.home.appendingPathComponent(".ssh"))
            try tree.link("ssh-link", to: tree.home.appendingPathComponent(".ssh/id").path)
            #expect(tree.read(".env") == .refused(ReviewFileReader.sensitive, byteSize: 0))
            #expect(tree.read("innocent.txt") == .refused(ReviewFileReader.sensitive, byteSize: 0))
            // A link out of the project is refused before it is followed; had it been
            // resolved, where it leads would still be refused as sensitive.
            #expect(tree.read("ssh-link") == .refused(ReviewFileReader.outside, byteSize: 0))
            let scope = ReadScope(projectRoot: tree.root, cwd: tree.root, home: tree.home.path)
            let realRoot = try #require(ReviewFileReader.realPath(tree.root.path))
            let key = try #require(ReviewFileReader.realPath(tree.home.appendingPathComponent(".ssh/id").path))
            #expect(ReviewFileReader.check(key, realRoot: realRoot, scope: scope) == ReviewFileReader.sensitive)
        }
    }

    @Test func symlinkEscapesAreRefused() throws {
        try withTree { tree in
            try tree.write("private.txt", Data("x".utf8), in: tree.outside)
            try tree.link("escape.txt", to: tree.outside.appendingPathComponent("private.txt").path)
            try tree.link("dir", to: tree.outside.path)
            try tree.link("inside.txt", to: "real.txt")
            try tree.write("real.txt", Data("ok\n".utf8))
            #expect(tree.read("escape.txt") == .refused(ReviewFileReader.outside, byteSize: 0))
            #expect(tree.read("dir/private.txt") == .refused(ReviewFileReader.outside, byteSize: 0))
            #expect(tree.read("inside.txt") == .text(lines: ["ok"], byteSize: 3))
        }
    }

    @Test func onlyRegularFiles() throws {
        try withTree { tree in
            try FileManager.default.createDirectory(at: tree.root.appendingPathComponent("folder"), withIntermediateDirectories: true)
            #expect(tree.read("folder") == .refused(ReviewFileReader.notRegular, byteSize: 0))
            let fifo = tree.root.appendingPathComponent("pipe").path
            #expect(mkfifo(fifo, 0o600) == 0)
            #expect(tree.read("pipe") == .refused(ReviewFileReader.notRegular, byteSize: 0))
        }
    }

    @Test func binaryAndOversizedFiles() throws {
        try withTree { tree in
            try tree.write("nul.bin", Data([0x41, 0, 0x42]))
            try tree.write("latin1.txt", Data([0x63, 0x61, 0x66, 0xE9]))
            try tree.write("big.txt", Data(repeating: 0x61, count: 11))
            #expect(tree.read("nul.bin") == .refused(ReviewFileReader.binary, byteSize: 3))
            #expect(tree.read("latin1.txt") == .refused(ReviewFileReader.binary, byteSize: 4))
            #expect(tree.read("big.txt", maxBytes: 10) == .refused(ReviewFileReader.tooLarge, byteSize: 11))
        }
    }

    @Test func unreadableFiles() throws {
        try withTree { tree in
            try tree.write("locked.txt", Data("x".utf8))
            let path = tree.root.appendingPathComponent("locked.txt").path
            chmod(path, 0)
            defer { chmod(path, 0o644) }
            #expect(tree.read("locked.txt") == .refused(ReviewFileReader.notFound, byteSize: 0))
        }
    }

    @Test func descriptorChecks() throws {
        try withTree { tree in
            let scope = ReadScope(projectRoot: tree.root, cwd: tree.root, home: tree.home.path)
            #expect(ReviewFileReader.descriptorPath(-1) == nil)
            #expect(ReviewFileReader.check(nil, realRoot: tree.root.path, scope: scope) == ReviewFileReader.outside)
            #expect(ReviewFileReader.check("/etc/hosts", realRoot: tree.root.path, scope: scope) == ReviewFileReader.outside)
            #expect(ReviewFileReader.realPath(tree.root.appendingPathComponent("nope").path) == nil)
            // A file swapped after the path check: the descriptor's own path is outside.
            try tree.write("a.txt", Data("x".utf8))
            let fd = open(tree.root.appendingPathComponent("a.txt").path, O_RDONLY)
            defer { close(fd) }
            let realRoot = try #require(ReviewFileReader.realPath(tree.root.path))
            let swapped = ReviewFileReader.read(opened: fd, realRoot: realRoot, scope: scope, maxBytes: 10) { _ in "/etc/hosts" }
            #expect(swapped == .refused(ReviewFileReader.outside, byteSize: 0))
            #expect(ReviewFileReader.read(opened: fd, realRoot: realRoot, scope: scope, maxBytes: 10) == .text(lines: ["x"], byteSize: 1))
        }
    }

    @Test func chunksAreBoundedAndSanitized() throws {
        try withTree { tree in
            let lines = (1...10).map { "line \($0)\t\u{1B}[31m" }
            try tree.write("f.txt", Data((lines.joined(separator: "\n") + "\n").utf8))
            let reader = tree.reader
            let first = reader.chunk(sessionId: "s", root: tree.root, path: "f.txt", startLine: 0, maxLines: 4)
            #expect(first.startLine == 1)
            #expect(first.lines.count == 4)
            #expect(first.totalLines == 10)
            #expect(!first.lines[0].contains("\u{1B}") && !first.lines[0].contains("\t"))
            #expect(!first.isLast)
            let last = reader.chunk(sessionId: "s", root: tree.root, path: "f.txt", startLine: 9)
            #expect(last.lines.count == 2)
            #expect(last.isLast)
            let past = reader.chunk(sessionId: "s", root: tree.root, path: "f.txt", startLine: 50)
            #expect(past.lines.isEmpty && past.isLast)
            let refused = reader.chunk(sessionId: "s", root: tree.root, path: "../x", startLine: 1)
            #expect(refused.refusal == ReviewFileReader.invalidPath && refused.isLast)
        }
    }

    @Test func chunksStopAtTheByteBudget() throws {
        try withTree { tree in
            let line = String(repeating: "y", count: ReviewLimits.maxLineCharacters - 1)
            let count = ReviewLimits.chunkBytes / line.utf8.count + 5
            try tree.write("wide.txt", Data(Array(repeating: line, count: count).joined(separator: "\n").utf8))
            let chunk = tree.reader.chunk(sessionId: "s", root: tree.root, path: "wide.txt", startLine: 1)
            #expect(chunk.lines.count < count)
            #expect(chunk.lines.joined().utf8.count <= ReviewLimits.chunkBytes)
        }
    }

    @Test func theHomeIsTheOneGiven() {
        #expect(ReviewFileReader(home: "/Users/someone").home == "/Users/someone")
    }
}
