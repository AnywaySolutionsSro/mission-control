import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct PackageCheckLimitTests {
    let tools = InitiativeFixtures.homebrew
    static let brew = URL(fileURLWithPath: "/opt/homebrew/bin/brew")

    func formulae(_ count: Int, name: (Int) -> String = { "pkg\($0)" }) -> [String: Any] {
        ["formulae": (0..<count).map { ["name": name($0), "installed_versions": ["1"], "current_version": "2"] }]
    }

    @Test func moreThanTwoThousandEntriesFailTheRun() async throws {
        #expect(BrewCheck.parse(formulae(2_001), brew: Self.brew) == .failed("brew printed too many entries"))
        guard case .facts(let facts, 0) = BrewCheck.parse(formulae(2_000), brew: Self.brew) else { Issue.record(); return }
        #expect(facts.count == 2_000)
        // Formulae and casks count together.
        let mixed: [String: Any] = ["formulae": formulae(1_500)["formulae"]!, "casks": formulae(501)["formulae"]!]
        #expect(BrewCheck.parse(mixed, brew: Self.brew) == .failed("brew printed too many entries"))
        let npm = Dictionary(uniqueKeysWithValues: (0...2_000).map { ("p\($0)", ["current": "1", "latest": "2"]) })
        let data = try JSONSerialization.data(withJSONObject: npm)
        #expect(await NpmCheck().run(CheckRunner(status: 1, stdout: data), tools: tools) == .failed("npm printed too many entries"))
        let pip = (0...2_000).map { ["name": "p\($0)", "version": "1", "latest_version": "2"] }
        let pipData = try JSONSerialization.data(withJSONObject: pip)
        #expect(await PipCheck().run(CheckRunner(stdout: pipData), tools: tools) == .failed("pip printed too many entries"))
    }

    @Test func hostileEntriesCostLinearWork() {
        // Names that pass the length check and fail only at their last byte: the worst case.
        let hostile: (Int) -> String = { String(repeating: "a", count: 127 - String($0).count) + "\($0)!" }
        // The bytes the patterns inspect, counted on this task only: no clock, so a busy
        // machine changes nothing.
        func work(_ count: Int) -> Int {
            let counter = ByteScanCounter()
            ByteScan.$counter.withValue(counter) {
                #expect(BrewCheck.parse(formulae(count, name: hostile), brew: Self.brew) == .facts([], skipped: count))
            }
            return counter.value
        }
        let single = work(500), quadruple = work(2_000)
        // Each entry costs at most its own bounded length, and four times the entries cost
        // exactly four times the work, where quadratic work would cost sixteen.
        #expect(single > 0)
        #expect(single <= 500 * PackageName.maxLength)
        #expect(quadruple == 4 * single, "500 entries inspected \(single) bytes, 2 000 inspected \(quadruple)")
    }

    @Test func npmAndPnpmExitingOneWithNoOutputFail() async {
        #expect(await NpmCheck().run(CheckRunner(status: 1, ""), tools: tools) == .failed("npm exited with status 1"))
        #expect(await PnpmCheck().run(CheckRunner(status: 1, " \n"), tools: tools) == .failed("pnpm exited with status 1"))
        #expect(await NpmCheck().run(CheckRunner(status: 0, ""), tools: tools) == .facts([], skipped: 0))
    }

    @Test func theAgentCLIsAreLeftOutByTheLastPartOfTheirName() {
        for name in ["codex", "claude-code", "@openai/codex", "@anthropic-ai/claude-code", "openai/tap/codex", "codex@0.172"] {
            #expect(PackageEntry.isAgentCLI(name))
        }
        for name in ["codexx", "my-codex", "@openai/codex-tools", "codex/tap/ripgrep", "claude"] { #expect(!PackageEntry.isAgentCLI(name)) }
        let json: [String: Any] = ["formulae": [
            ["name": "openai/tap/codex", "installed_versions": ["0.172.0"], "current_version": "0.180.0"],
            ["name": "codex@0.172", "installed_versions": ["0.172.0"], "current_version": "0.172.5"],
        ]]
        #expect(BrewCheck.parse(json, brew: Self.brew) == .facts([], skipped: 0))
    }

    @Test func aCaskVersionWithACommaIsShownAndTheCommandUsesOnlyTheName() {
        let json: [String: Any] = [
            "casks": [["name": "docker", "installed_versions": ["4.30.0,149282"], "current_version": "4.31.0,150000"]],
            "formulae": [["name": "ripgrep", "installed_versions": ["14,1"], "current_version": "15"]],
        ]
        let cask = SuggestionFact(
            kind: .brewCask, subject: "docker", projectPath: nil, title: "Update docker",
            detail: "4.30.0,149282 → 4.31.0,150000 (Homebrew cask)", urgency: .info,
            facts: "4.30.0,149282->4.31.0,150000", action: .copyCommand(["brew", "upgrade", "--cask", "docker"]))
        // A formula's version may not hold a comma.
        #expect(BrewCheck.parse(json, brew: Self.brew) == .facts([cask], skipped: 1))
    }
}
