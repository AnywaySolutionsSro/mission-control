import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// "Export": the conversation as Markdown inside the session's own checkout.
@Suite(.timeLimit(.minutes(1))) struct SessionExportTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, _ kind: TimelineItem.Kind) -> TimelineItem {
        TimelineItem(id: id, at: Self.at, kind: kind)
    }

    @Test func exportWritesAnArtifactInsideTheProject() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        drivers.last?.emit(.item(item("u1", .userMessage(text: "fix the \u{1B}[31mbug"))))
        drivers.last?.emit(.item(item("a1", .assistantText(text: "Done.\u{202E}"))))
        #expect(await eventually { await h.timelineItems(id).count == 2 })
        let name = SessionExport.fileName(sessionId: id, at: h.clock.now)
        let reply = await h.engine.handle(.runCommand(sessionId: id, command: .export))
        #expect(reply == [.commandOutput(sessionId: id, command: .export, output: .text("Exported to .octopod/exports/\(name)"))])
        let file = URL(fileURLWithPath: h.project).appendingPathComponent(".octopod/exports/\(name)")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix("# fix the bug\n"))
        #expect(text.contains("## You\n\nfix the bug\n"))
        #expect(text.contains("## Claude\n\nDone.\n"))
        #expect(!text.contains("\u{1B}"))
        #expect(!text.contains("\u{202E}"))
        // Nothing is ever replaced: a second export in the same second fails.
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .export)) == [.error(HostEngine.exportFailed)])
    }

    @Test func aSymlinkOnTheWayRefusesTheExport() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let elsewhere = try h.makeFolder("elsewhere")
        try FileManager.default.createSymbolicLink(
            atPath: URL(fileURLWithPath: h.project).appendingPathComponent(".octopod").path, withDestinationPath: elsewhere)
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .export)) == [.error(HostEngine.exportFailed)])
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    @Test func everyKindIsWrittenAndTheExportIsCut() {
        let call = ToolCall(
            toolUseId: "t1", name: "Bash", summary: "ls\u{1B}[0m", detail: nil, status: .succeeded, durationMs: nil, filePath: nil,
            linesAdded: nil, linesRemoved: nil)
        let items = [
            item("t", .toolCall(call)), item("p", .plan([PlanStep(title: "one", state: .done), PlanStep(title: "two", state: .pending)])),
            item("n", .notice(text: "The turn was interrupted.")), item("x", .unknown),
        ]
        let text = SessionExport.markdown(title: "t", agent: .codex, items: items, at: Self.at)
        #expect(text.contains("- Bash: ls (succeeded)"))
        #expect(text.contains("- [x] one\n- [ ] two"))
        #expect(text.contains("> The turn was interrupted."))
        #expect(SessionExport.block(item("a", .assistantText(text: "hi")), speaker: "Codex") == "\n## Codex\n\nhi\n")
        let long = (0..<200).map { item("a\($0)", .assistantText(text: String(repeating: "x", count: SessionExport.maxTextBytes))) }
        let cut = SessionExport.markdown(title: "t", agent: .claude, items: long, at: Self.at)
        #expect(cut.utf8.count < SessionExport.maxBytes + 200)
        #expect(cut.hasSuffix("longer than an export holds._\n"))
    }

    @Test func theNameHoldsOnlySafeCharacters() {
        #expect(SessionExport.fileName(sessionId: "../../etc/x", at: Self.at) == "2027-01-15-080000-etcx.md")
        #expect(SessionExport.fileName(sessionId: "00000000-0000", at: Self.at) == "2027-01-15-080000-00000000.md")
    }

    @Test func aMissingOrUnwritableCheckoutIsRefused() throws {
        #expect(SessionExport.write("x", name: "a.md", checkout: "/nowhere/at/all") == .failure(.folder))
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-export-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data().write(to: base.appendingPathComponent(".octopod"))
        #expect(SessionExport.write("x", name: "a.md", checkout: base.path) == .failure(.folder))
        try FileManager.default.removeItem(at: base.appendingPathComponent(".octopod"))
        try FileManager.default.createDirectory(at: base.appendingPathComponent(".octopod"), withIntermediateDirectories: true)
        try Data().write(to: base.appendingPathComponent(".octopod/exports"))
        #expect(SessionExport.write("x", name: "a.md", checkout: base.path) == .failure(.folder))
        try FileManager.default.removeItem(at: base.appendingPathComponent(".octopod/exports"))
        #expect(SessionExport.write("x", name: "a.md", checkout: base.path) == .success(".octopod/exports/a.md"))
        let ignore = base.appendingPathComponent(".octopod/.gitignore")
        #expect(try String(contentsOf: ignore, encoding: .utf8) == "*\n")
        // An existing one is kept as it is.
        try Data("keep\n".utf8).write(to: ignore)
        #expect(SessionExport.write("y", name: "c.md", checkout: base.path) == .success(".octopod/exports/c.md"))
        #expect(try String(contentsOf: ignore, encoding: .utf8) == "keep\n")
        #expect(SessionExport.write("x", name: "a.md", checkout: base.path) == .failure(.write))
        #expect(SessionExport.write("x", name: "b.md", checkout: base.path, bytes: { _, _ in false }) == .failure(.write))
        #expect(!SessionExport.writeAll(-1, Data("x".utf8)))
        // A checkout that is a file, and one whose folders cannot be made.
        let file = base.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        #expect(SessionExport.write("x", name: "a.md", checkout: file.path) == .failure(.folder))
        let locked = base.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(SessionExport.write("x", name: "a.md", checkout: locked.path) == .failure(.folder))
        #expect(SessionExport.writeAll(-1, Data()))
    }

    @Test func withoutATimelineThereIsNothingToExport() async throws {
        let h = try EngineHarness(drivers: ComposeDrivers().drivers)
        defer { h.cleanup() }
        try await h.engine.start()
        let id = try await h.start()
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .export)) == [.error(HostEngine.exportFailed)])
    }
}
