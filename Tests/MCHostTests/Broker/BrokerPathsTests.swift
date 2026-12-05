import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite struct BrokerPathsTests {
    static let id = "0e8a2c1d-aaaa-bbbb-cccc-1234567890ab"
    static let other = "1f9b3d2e-aaaa-bbbb-cccc-1234567890ab"

    let temp: TempDir
    let paths: BrokerPaths

    init() throws {
        temp = try TempDir()
        paths = BrokerPaths(dataRoot: temp.url)
    }

    private func meta(_ sessionId: String = id, build: String = "1.4.0-312", agent: ProcessIdentity? = nil, executable: String = "/usr/local/bin/claude", final: Bool = false) -> BrokerMeta {
        BrokerMeta(
            sessionId: sessionId, build: build, protocol: 1,
            broker: ProcessIdentity(pid: 700, pgid: 700, startedAt: Date(timeIntervalSinceReferenceDate: 812_345_678.123456)),
            agent: agent, agentExecutable: executable, journalVersion: Journal.formatVersion, final: final
        )
    }

    /// `<root>/agents/<sessionId>/meta.json`, in a folder made for it.
    private func url(for sessionId: String) throws -> URL {
        let folder = try paths.folder(sessionId)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try paths.meta(sessionId)
    }

    @Test func socketPathsAreShortAndIdsAreUuids() throws {
        defer { temp.cleanUp() }
        #expect(throws: BrokerPathError.invalidSessionId) { try paths.folder("../x") }
        #expect(throws: BrokerPathError.invalidSessionId) { try paths.socket("../x") }
        #expect(throws: BrokerPathError.invalidSessionId) { try paths.meta("") }
        #expect(try paths.socket("0e8a2c1d-aaaa-bbbb-cccc-1234567890ab").lastPathComponent == "0e8a2c1daaaa.sock")
        #expect(try paths.socket("0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB").lastPathComponent == "0e8a2c1daaaa.sock")
        #expect(throws: BrokerPathError.socketPathTooLong) {
            try BrokerPaths(dataRoot: URL(fileURLWithPath: "/" + String(repeating: "d", count: 90))).socket(Self.id)
        }
        let root = URL(fileURLWithPath: "/" + String(repeating: "d", count: 77))
        #expect(try BrokerPaths(dataRoot: root).socket(Self.id).path.utf8.count == BrokerPaths.maxSocketPath)
        #expect(throws: BrokerPathError.socketPathTooLong) { try BrokerPaths(dataRoot: root.appendingPathComponent("e")).socket(Self.id) }
    }

    @Test func everyPathIsUnderTheDataRoot() throws {
        defer { temp.cleanUp() }
        #expect(paths.dataRoot == temp.url)
        #expect(paths == BrokerPaths(dataRoot: temp.url))
        #expect(paths.agents.path == temp.url.path + "/agents")
        #expect(try paths.folder(Self.id).path == temp.url.path + "/agents/" + Self.id)
        #expect(try paths.folder("0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB").lastPathComponent == "0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB")
        #expect(try paths.socket(Self.id).path == temp.url.path + "/agents/0e8a2c1daaaa.sock")
        #expect(try paths.meta(Self.id).path == temp.url.path + "/agents/" + Self.id + "/meta.json")
        #expect(paths.installedBinary(build: "1.4.0-312").path == temp.url.path + "/bin/octopod-agentd-1.4.0-312")
        #expect(paths.installedBinary(build: "../../etc/x y").path == temp.url.path + "/bin/octopod-agentd-.._.._etc_x_y")
        #expect(paths.installedBinary(build: "").lastPathComponent == "octopod-agentd-")
    }

    @Test func onlyUuidsAreSessionIds() {
        defer { temp.cleanUp() }
        #expect(BrokerPaths.isSessionId(Self.id))
        #expect(BrokerPaths.isSessionId("0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB"))
        let refused = [
            "", "..", "0e8a2c1d-aaaa-bbbb-cccc-1234567890a", "0e8a2c1d-aaaa-bbbb-cccc-1234567890abc", "0e8a2c1daaaa-bbbb-cccc-1234567890ab-",
            "0e8a2c1d-aaaa-bbbb-cccc-1234567890ag", "0e8a2c1d/aaaa-bbbb-cccc-1234567890ab", "0e8a2c1d-aaaa-bbbb-cccc-12345678\u{0}0ab",
            "0e8a2c1d-aaaa-bbbb-cccc-1234567890a\u{0661}", "0e8a2c1d_aaaa_bbbb_cccc_1234567890ab",
        ]
        for bad in refused { #expect(!BrokerPaths.isSessionId(bad), "\(bad)") }
    }

    @Test func metaIsWrittenPrivatelyAndReadBack() throws {
        defer { temp.cleanUp() }
        let agent = ProcessIdentity(pid: 701, pgid: 701, startedAt: Date(timeIntervalSinceReferenceDate: 812_345_679.5))
        let written = meta(agent: agent)
        let file = try url(for: Self.id)
        try written.write(to: file)
        #expect(TempDir.mode(file) == 0o600)
        #expect(BrokerMeta.read(file, expecting: Self.id) == written)       // the identities come back exactly
        try meta(final: true).write(to: file)
        #expect(BrokerMeta.read(file, expecting: Self.id)?.final == true)
        #expect(BrokerMeta.read(file, expecting: Self.id)?.agent == nil)
        #expect(throws: (any Error).self) { try written.write(to: temp.file("no/such/meta.json")) }
        #expect(throws: BrokerLineError.tooLarge) { try meta(executable: "/" + String(repeating: "p", count: BrokerMeta.maxBytes)).write(to: file) }
    }

    @Test func metaMustMatchItsFolder() throws {
        defer { temp.cleanUp() }
        let (mine, theirs) = (try url(for: Self.id), try url(for: Self.other))
        try meta(Self.id).write(to: mine)
        try meta(Self.id).write(to: theirs)
        #expect(BrokerMeta.read(mine, expecting: Self.id) != nil)
        #expect(BrokerMeta.read(mine, expecting: Self.other) == nil)       // the caller expects another session
        #expect(BrokerMeta.read(theirs, expecting: Self.other) == nil)     // the file names another session
        #expect(BrokerMeta.read(theirs, expecting: Self.id) == nil)        // the folder is another session's
        #expect(BrokerMeta.read(mine, expecting: "../x") == nil)
        let oversized = try url(for: Self.other)
        let theirOwn = try BrokerLine.encode(meta(Self.other), maxBytes: .max)
        try (Data(repeating: 0x20, count: 100) + theirOwn).write(to: oversized)
        #expect(BrokerMeta.read(oversized, expecting: Self.other) == meta(Self.other))
        try (Data(repeating: 0x20, count: BrokerMeta.maxBytes) + theirOwn).write(to: oversized)
        #expect(BrokerMeta.read(oversized, expecting: Self.other) == nil)
        #expect(BrokerMeta.read(try paths.meta("2a0c4e3f-aaaa-bbbb-cccc-1234567890ab"), expecting: "2a0c4e3f-aaaa-bbbb-cccc-1234567890ab") == nil)
    }

    @Test func aMetaThatCouldMisleadIsRefused() throws {
        defer { temp.cleanUp() }
        let file = try url(for: Self.id)
        let good = meta(agent: ProcessIdentity(pid: 701, pgid: 701, startedAt: Date(timeIntervalSinceReferenceDate: 5)))
        #expect(good.isValid)
        let started = Date(timeIntervalSinceReferenceDate: 5)
        let bad: [BrokerMeta] = [
            meta(build: "../../bin/sh"), meta(build: ""), meta(executable: "claude"), meta(executable: "/bin/\u{0}sh"),
            meta(executable: "/" + String(repeating: "p", count: 1_024)),
            meta(agent: ProcessIdentity(pid: 1, pgid: 701, startedAt: started)), meta(agent: ProcessIdentity(pid: 701, pgid: 0, startedAt: started)),
            meta(agent: ProcessIdentity(pid: -1, pgid: -1, startedAt: started)),
            BrokerMeta(sessionId: Self.id, build: "dev", protocol: 0, broker: good.broker, agent: nil, agentExecutable: "/bin/x", journalVersion: 1, final: false),
            BrokerMeta(sessionId: Self.id, build: "dev", protocol: 1, broker: good.broker, agent: nil, agentExecutable: "/bin/x", journalVersion: 0, final: false),
            BrokerMeta(sessionId: Self.id, build: "dev", protocol: 1, broker: ProcessIdentity(pid: 0, pgid: 0, startedAt: started), agent: nil, agentExecutable: "/bin/x", journalVersion: 1, final: false),
        ]
        for meta in bad {
            #expect(!meta.isValid)
            try BrokerLine.encode(meta, maxBytes: .max).write(to: file)
            #expect(BrokerMeta.read(file, expecting: Self.id) == nil)
        }
        for junk in ["", "{}", "[1]", #"{"sessionId":"0e8a2c1d-aaaa-bbbb-cccc-1234567890ab"}"#] {
            try Data(junk.utf8).write(to: file)
            #expect(BrokerMeta.read(file, expecting: Self.id) == nil)
        }
        // A link out of the data folder is never followed.
        let outside = temp.file("outside.json")
        try BrokerLine.encode(good, maxBytes: .max).write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        #expect(BrokerMeta.read(file, expecting: Self.id) == nil)
    }

    @Test func aSessionFolderThatIsALinkOrOpenToOthersIsRefused() throws {
        defer { temp.cleanUp() }
        let file = try url(for: Self.id)
        try meta().write(to: file)
        let folder = try paths.folder(Self.id)
        chmod(folder.path, 0o750)
        #expect(BrokerMeta.read(file, expecting: Self.id) == nil)
        chmod(folder.path, 0o700)
        #expect(BrokerMeta.read(file, expecting: Self.id) != nil)
        // The folder of another session is a link to this one: its meta would name this session.
        let elsewhere = temp.file(Self.id)
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        #expect(BrokerMeta.read(file, expecting: Self.id) == nil)
        #expect(BrokerMeta.read(elsewhere.appendingPathComponent("meta.json"), expecting: Self.id) != nil)
    }
}
