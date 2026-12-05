import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// When the live golden run is on: only from `scripts/supervisor-goldens.sh`, which sets all
/// three variables after the user opted in with `OCTOPOD_LIVE=1`. `scripts/check.sh` sets none,
/// so in the gate this suite is skipped and nothing reaches the network.
enum GoldenLive {
    static let environment = ProcessInfo.processInfo.environment
    static var key: String? { environment["OCTOPOD_GOLDENS_KEY"].flatMap { $0.isEmpty ? nil : $0 } }
    static var output: String? { environment["OCTOPOD_GOLDENS_OUT"].flatMap { $0.isEmpty ? nil : $0 } }
    static var isOn: Bool { environment["OCTOPOD_LIVE"] == "1" && key != nil && output != nil }
}

/// The key the script was given, for this run only: never the app's Keychain item.
struct GoldenKey: APIKeyProvider {
    let key: String

    func apiKey() async -> String? { key }
}

/// The live golden tasks (assistant spec §11, layer 2): each runs on a fresh Supervisor over
/// the fixture repository, in a temporary data folder, against the real Messages API, and is
/// scored by the coded rubric. The results go to `OCTOPOD_GOLDENS_OUT`.
@Suite(.enabled(if: GoldenLive.isOn, "live, opt-in: run scripts/supervisor-goldens.sh"), .serialized)
struct GoldenLiveTests {
    // Twelve live turns of up to eight requests each take longer than the gate's minute.
    @Test(.timeLimit(.minutes(20))) func theTwelveTasksOnTheAPIBrain() async throws {
        let key = try #require(GoldenLive.key)
        let output = try #require(GoldenLive.output)
        var scores: [GoldenScore] = []
        for task in GoldenTask.all {
            let outcome = try await Self.run(task, key: key)
            scores.append(task.score(outcome))
        }
        let previous = GoldenLive.environment["OCTOPOD_GOLDENS_PREVIOUS"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        let date = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        let report = GoldenReport.markdown(
            brain: "api", date: date, model: SupervisorRunKind.chat.model, scores: scores, previous: previous)
        try Data(report.utf8).write(to: URL(fileURLWithPath: output))
    }

    /// One task on a fresh service: its own temporary folder, store, project and sessions.
    static func run(_ task: GoldenTask, key: String) async throws -> GoldenOutcome {
        let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("octopod-goldens-" + UUID().uuidString)
        let root = folder.appendingPathComponent(GoldenFixture.projectName)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try GoldenFixture.write(to: root)
        let store = try Store(path: folder.appendingPathComponent("octopod.sqlite").path)
        let now = Date()
        for session in GoldenFixture.sessions(projectPath: root.path, at: now) { try store.upsert(session) }
        try store.insert(GoldenFixture.pendingDecision(at: now))
        let info = ProjectInfo(name: GoldenFixture.projectName, path: root.path)
        let service = SupervisorService(
            store: store, keys: GoldenKey(key: key), budget: SupervisorBudgetConfig(billingDay: 1), projects: { [info] },
            timeline: { _ in [] }, app: app(now: now), runner: SupervisorFakeGit(), git: .fake, http: URLSessionExchanger(),
            clock: { Date() }, calendar: .current, log: { _ in }, home: "")
        let message: ClientMessage = task.place == .panel
            ? .sendSupervisorMessage(text: task.ask, context: nil)
            : .sendThreadMessage(projectPath: root.path, text: task.ask, ideaId: nil)
        let refused = await service.handle(message, client: nil).compactMap(\.errorText)
        await service.waitForRuns()
        let ledger = SupervisorStore(store: store)
        let thread = task.place == .panel ? try ledger.globalThread() : try ledger.thread(projectPath: root.path)
        guard let reply = thread.last, reply.role == .supervisor else {
            let error = try store.rawDatabase.query("SELECT COALESCE(error, '') FROM supervisor_runs ORDER BY started_at DESC LIMIT 1") {
                try $0.text(0)
            }.first
            return GoldenOutcome(answer: "", actions: [], failure: (refused + [error ?? "no answer"]).joined(separator: "; "))
        }
        return GoldenOutcome(answer: reply.body, actions: [reply.action].compactMap { $0 })
    }

    /// The engine as the tasks see it: the fixture's transcript, changes, diff and checks.
    static func app(now: Date) -> SupervisorAppAccess {
        var app = SupervisorAppAccess()
        app.sessionActivity = { id, limit in id == GoldenFixture.workSession ? Array(GoldenFixture.transcript(at: now).suffix(limit)) : [] }
        app.changes = { id, _ in id == GoldenFixture.reviewSession ? GoldenFixture.changes : nil }
        app.fileDiff = { id, _, _ in id == GoldenFixture.reviewSession ? GoldenFixture.diff : nil }
        app.sessionWork = { id in
            id == GoldenFixture.workSession ? SupervisorSessionWork(calls: GoldenFixture.transcript(at: now), reviewOpenedAt: nil) : nil
        }
        return app
    }
}
