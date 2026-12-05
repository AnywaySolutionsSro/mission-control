import Foundation
import MCProtocol
import Testing
@testable import MCCore

/// A1: only regular files and bundles inside the project are served; symlink escapes,
/// `..`, secrets and oversized files are refused; reads re-identify the file.
@Suite struct ArtifactScopeTests {
    struct Box {
        let base: URL
        var project: URL { base.appendingPathComponent("project") }
        var outside: URL { base.appendingPathComponent("outside") }
        var home: URL { base.appendingPathComponent("home") }

        init() throws {
            let tmp = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)))
            base = tmp.appendingPathComponent("mccore-artifact-\(UUID().uuidString.prefix(8))")
            let fm = FileManager.default
            for dir in ["project/build/App.app/Contents/MacOS", "project/src", "project/plain", "outside", "home/.ssh/proj"] {
                try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try write("project/src/main.swift", "hello world")
            try write("project/build/App.app/Contents/MacOS/App", "binary")
            try write("project/build/App.app/Contents/Info.plist", "plist")
            try write("outside/private.txt", "secret")
            try write("home/.ssh/proj/a.txt", "a")
        }

        func write(_ relative: String, _ text: String) throws {
            try Data(text.utf8).write(to: base.appendingPathComponent(relative))
        }

        func scope(maxBytes: Int64 = ArtifactLimits.maxDownloadBytes) -> ArtifactScope {
            ArtifactScope(projectRoot: project.path, home: home.path, maxBytes: maxBytes)
        }

        func link(_ relative: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: project.appendingPathComponent(relative).path, withDestinationPath: target)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    @Test func aFileInsideTheProjectIsServed() throws {
        let box = try Box()
        defer { box.remove() }
        guard case .success(.file(let path, let size, _, _)) = box.scope().check("src/main.swift") else {
            Issue.record("expected a file")
            return
        }
        #expect(path.hasSuffix("/project/src/main.swift"))
        #expect(size == 11)
        #expect(box.scope().check("src/main.swift").map(\.path) == .success(path))
    }

    @Test func aBundleIsServedWithItsTotalSize() throws {
        let box = try Box()
        defer { box.remove() }
        guard case .success(.bundle(let path, let size, _)) = box.scope().check("build/App.app") else {
            Issue.record("expected a bundle")
            return
        }
        #expect(path.hasSuffix("/build/App.app"))
        #expect(size == 11)
    }

    @Test func invalidPathsAreRefused() throws {
        let box = try Box()
        defer { box.remove() }
        let long = String(repeating: "a", count: ArtifactLimits.maxPathBytes + 1)
        for path in ["", "/etc/passwd", "~/x", "../outside/private.txt", "src/../../outside/private.txt", "./src/main.swift",
                     "src/\u{1}x", "src/\u{7F}", long, "//"] {
            #expect(box.scope().check(path) == .failure(.invalidPath), "\(path)")
        }
    }

    @Test func sensitiveNamesAreRefusedAnywhere() throws {
        let box = try Box()
        defer { box.remove() }
        try box.write("project/.env", "TOKEN=1")
        try box.write("project/server.PEM", "k")
        for path in [".env", ".env.local", "server.PEM", "keys/id_ed25519", ".git/config", "a/.ssh/x", "credentials.json", "x.p12"] {
            #expect(box.scope().check(path) == .failure(.sensitive), "\(path)")
        }
        #expect(ArtifactScope.isSensitive(component: "Secrets"))
        #expect(!ArtifactScope.isSensitive(component: "environment.swift"))
    }

    @Test func symlinkEscapesAreRefused() throws {
        let box = try Box()
        defer { box.remove() }
        try box.link("escape.txt", to: box.outside.appendingPathComponent("private.txt").path)
        try box.link("escapedir", to: box.outside.path)
        try box.link("toenv", to: box.project.appendingPathComponent("src").path)
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent(".aws"), withIntermediateDirectories: true)
        try box.write("project/.aws/creds.txt", "k")
        try box.link("awsdir", to: box.project.appendingPathComponent(".aws").path)
        #expect(box.scope().check("escape.txt") == .failure(.outside))
        #expect(box.scope().check("escapedir/private.txt") == .failure(.outside))
        // A link inside the project to a secret is judged by where it lands.
        #expect(box.scope().check("awsdir/creds.txt") == .failure(.sensitive))
        #expect(box.scope().check("toenv/main.swift").map(\.path) == box.scope().check("src/main.swift").map(\.path))
    }

    @Test func aProjectUnderAHomeSecretIsRefused() throws {
        let box = try Box()
        defer { box.remove() }
        let scope = ArtifactScope(projectRoot: box.home.appendingPathComponent(".ssh/proj").path, home: box.home.path)
        #expect(scope.check("a.txt") == .failure(.sensitive))
    }

    @Test func missingThingsAndOtherKindsAreRefused() throws {
        let box = try Box()
        defer { box.remove() }
        #expect(box.scope().check("nope.txt") == .failure(.notFound))
        #expect(box.scope().check("plain") == .failure(.notServable))
        try box.link("loop", to: "loop")
        #expect(box.scope().check("loop") == .failure(.notFound))
        try box.link("dangling", to: box.project.appendingPathComponent("gone").path)
        #expect(box.scope().check("dangling") == .failure(.notFound))
        mkfifo(box.project.appendingPathComponent("fifo").path, 0o600)
        #expect(box.scope().check("fifo") == .failure(.notServable))
        let noRoot = ArtifactScope(projectRoot: box.base.appendingPathComponent("missing").path, home: box.home.path)
        #expect(noRoot.check("x") == .failure(.outside))
        let relativeRoot = ArtifactScope(projectRoot: "relative", home: box.home.path)
        #expect(relativeRoot.check("x") == .failure(.outside))
    }

    @Test func sizeCapsApplyToFilesAndBundles() throws {
        let box = try Box()
        defer { box.remove() }
        #expect(box.scope(maxBytes: 5).check("src/main.swift") == .failure(.tooLarge))
        #expect(box.scope(maxBytes: 7).check("build/App.app") == .failure(.tooLarge))
        let few = ArtifactScope(projectRoot: box.project.path, home: box.home.path, maxBundleEntries: 2)
        #expect(few.check("build/App.app") == .failure(.tooLarge))
    }

    @Test func aBundleHoldingASecretIsRefused() throws {
        let box = try Box()
        defer { box.remove() }
        try box.write("project/build/App.app/Contents/.env", "x")
        #expect(box.scope().check("build/App.app") == .failure(.sensitive))
    }

    @Test func refusalsMapToWireCodes() {
        #expect(ArtifactScope.Refusal.notFound.code == .notFound)
        #expect(ArtifactScope.Refusal.tooLarge.code == .tooLarge)
        for refusal in [ArtifactScope.Refusal.invalidPath, .outside, .sensitive, .notServable] {
            #expect(refusal.code == .refused)
        }
    }

    // MARK: Reading

    @Test func readsInChunksUntilEOF() throws {
        let box = try Box()
        defer { box.remove() }
        guard case .success(.file(let path, _, _, let identity)) = box.scope().check("src/main.swift") else {
            Issue.record("expected a file")
            return
        }
        let first = try ArtifactScope.read(path, identity: identity, offset: 0, length: 5)
        #expect(first.0 == Data("hello".utf8) && !first.eof)
        let last = try ArtifactScope.read(path, identity: identity, offset: 5, length: 100)
        #expect(last.0 == Data(" world".utf8) && last.eof)
        let past = try ArtifactScope.read(path, identity: identity, offset: 50, length: 5)
        #expect(past.0.isEmpty && past.eof)
    }

    @Test func aReadThatFailsIsRefusedNotEmpty() throws {
        let box = try Box()
        defer { box.remove() }
        guard case .success(.file(let path, _, _, let identity)) = box.scope().check("src/main.swift") else {
            Issue.record("expected a file")
            return
        }
        #expect(throws: ArtifactScope.ReadError.changed) {
            try ArtifactScope.read(path, identity: identity, offset: 0, length: 5, reading: { _, _, _, _ in -1 })
        }
        // A short read is still what was read, and the end.
        let short = try ArtifactScope.read(path, identity: identity, offset: 0, length: 5, reading: { fd, buffer, _, offset in
            pread(fd, buffer, 2, offset)
        })
        #expect(short.0 == Data("he".utf8) && short.eof)
    }

    @Test func aSwappedOrMissingFileIsRefused() throws {
        let box = try Box()
        defer { box.remove() }
        guard case .success(.file(let path, _, _, let identity)) = box.scope().check("src/main.swift") else {
            Issue.record("expected a file")
            return
        }
        let file = URL(fileURLWithPath: path)
        try FileManager.default.removeItem(at: file)
        #expect(throws: ArtifactScope.ReadError.changed) { try ArtifactScope.read(path, identity: identity, offset: 0, length: 1) }
        try Data("other".utf8).write(to: file)
        #expect(throws: ArtifactScope.ReadError.changed) { try ArtifactScope.read(path, identity: identity, offset: 0, length: 1) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: box.outside.appendingPathComponent("private.txt").path)
        #expect(throws: ArtifactScope.ReadError.changed) { try ArtifactScope.read(path, identity: identity, offset: 0, length: 1) }
        let dir = box.project.appendingPathComponent("plain").path
        var info = stat()
        stat(dir, &info)
        let dirIdentity = ArtifactScope.Identity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
        #expect(throws: ArtifactScope.ReadError.changed) { try ArtifactScope.read(dir, identity: dirIdentity, offset: 0, length: 1) }
    }
}
