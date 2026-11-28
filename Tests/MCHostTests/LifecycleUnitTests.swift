import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct ModelCatalogTests {
    @Test func claudeTakesItsAliasesFullIdsAndEfforts() {
        let catalog = ModelCatalog.claude
        #expect(catalog.validate(model: "opus", effort: "high") == .success(LaunchChoice(model: "opus", effort: "high")))
        #expect(catalog.validate(model: "opus[1m]", effort: nil) == .success(LaunchChoice(model: "opus[1m]")))
        #expect(catalog.validate(model: "claude-opus-5-5", effort: "ultracode")
            == .success(LaunchChoice(model: "claude-opus-5-5", effort: "ultracode")))
        #expect(catalog.validate(model: "claude-sonnet-5-5[1m]", effort: nil).isSuccess)
        #expect(catalog.validate(model: "", effort: "") == .success(LaunchChoice()))
        #expect(catalog.validate(model: nil, effort: "max") == .success(LaunchChoice(effort: "max")))
    }

    @Test(arguments: ["gpt-6", "claude", "claude-", "Claude-opus", "claude-opus; rm", "--model", "opus\n",
                      "claude-" + String(repeating: "a", count: 64)])
    func claudeRefusesAnythingElse(_ model: String) {
        #expect(ModelCatalog.claude.validate(model: model, effort: nil) == .failure(LifecycleFailure("unknown model")))
    }

    @Test func effortsMustBeKnown() {
        #expect(ModelCatalog.claude.validate(model: "opus", effort: "turbo") == .failure(LifecycleFailure("unknown effort")))
        #expect(ModelCatalog.claude.validate(model: "claude-opus-5-5", effort: "minimal")
            == .failure(LifecycleFailure("unknown effort")))
        #expect(ModelCatalog.codexFallback.validate(model: "gpt-6.2-sol", effort: "max")
            == .failure(LifecycleFailure("unknown effort")))
        #expect(ModelCatalog.codexFallback.validate(model: "claude-opus-5-5", effort: nil)
            == .failure(LifecycleFailure("unknown model")))
    }

    @Test func codexModelsAreReadFromItsCatalog() throws {
        let json = """
            {"models":[
              {"slug":"gpt-6.2-sol","display_name":"GPT‑6.2 \\u001b[31mSol","visibility":"list",
               "default_reasoning_level":"high",
               "supported_reasoning_levels":[{"effort":"low"},{"effort":"high"},{"effort":"ultra"},{"effort":"BAD"}]},
              {"slug":"gpt-6.2-sol","visibility":"list","supported_reasoning_levels":["low"]},
              {"slug":"hidden","visibility":"hide","supported_reasoning_levels":["low"]},
              {"slug":"Bad Slug","supported_reasoning_levels":["low"]},
              {"slug":"no-levels","supported_reasoning_levels":[]},
              {"slug":"plain","supported_reasoning_levels":["medium","weird"],"default_reasoning_level":"max"},
              7
            ]}
            """
        let catalog = try #require(CodexModelList.parse(Data(json.utf8)))
        #expect(catalog.models == [
            AgentModelOption(id: "gpt-6.2-sol", label: "GPT‑6.2 Sol", efforts: ["low", "high", "ultra"], defaultEffort: "high"),
            AgentModelOption(id: "plain", label: "plain", efforts: ["medium"], defaultEffort: nil),
        ])
        #expect(catalog.efforts == ["low", "medium", "high", "ultra"])
        #expect(catalog.validate(model: "plain", effort: "high") == .failure(LifecycleFailure("unknown effort")))
        #expect(catalog.validate(model: nil, effort: "ultra").isSuccess)
        let array = try #require(CodexModelList.parse(Data(#"[{"slug":"a1","supported_reasoning_levels":["low"]}]"#.utf8)))
        #expect(array.models.map(\.id) == ["a1"])
    }

    @Test(arguments: ["not json", "{}", "[]", #"{"models":[{"slug":"x"}]}"#])
    func anUnusableCatalogIsNone(_ text: String) {
        #expect(CodexModelList.parse(Data(text.utf8)) == nil)
    }

    @Test func theCuratedListsAreSane() {
        #expect(ModelCatalog.claude.models.allSatisfy { $0.efforts == ModelCatalog.claudeEfforts })
        #expect(ModelCatalog.codexFallback.models.allSatisfy { ModelCatalog.isSlug($0.id) })
        #expect(ModelCatalog.codex([]).efforts.isEmpty)
        #expect(!ModelCatalog.isSlug(String(repeating: "a", count: 65)))
    }
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

@Suite struct LaunchFlagsTests {
    @Test func claudeFlags() {
        #expect(LaunchFlags.claude(LaunchChoice()) == [])
        #expect(LaunchFlags.claude(LaunchChoice(model: "opus", effort: "high")) == ["--model", "opus", "--effort", "high"])
        #expect(LaunchFlags.claude(LaunchChoice(effort: "low")) == ["--effort", "low"])
    }

    @Test func codexFlagsAlwaysTurnTheUpdateCheckOff() {
        #expect(LaunchFlags.codex(LaunchChoice()) == ["-c", "check_for_update_on_startup=false"])
        #expect(LaunchFlags.codex(LaunchChoice(model: "gpt-6.2-sol", effort: "high")) == [
            "-m", "gpt-6.2-sol", "-c", #"model_reasoning_effort="high""#, "-c", "check_for_update_on_startup=false",
        ])
    }

    @Test func claudeResumeRepeatsEveryFlag() {
        let args = LaunchFlags.claudeResume(
            claudePath: "/c", conversationId: "id-1", settings: URL(fileURLWithPath: "/s/1.json"), mode: .bypass,
            choice: LaunchChoice(model: "sonnet", effort: "max"))
        #expect(args == [
            "/c", "--resume", "id-1", "--settings", "/s/1.json", "--permission-mode", "bypassPermissions",
            "--model", "sonnet", "--effort", "max",
        ])
    }

    @Test func codexResumeKeepsTheLaunchFlags() {
        let launch = ["/x/codex", "--cd", "/p", "--sandbox", "workspace-write", "-c", "hooks.Stop=[]"]
        #expect(LaunchFlags.codexResume(launch: launch, threadId: "t", choice: LaunchChoice(model: "m1")) == [
            "/x/codex", "resume", "t", "--cd", "/p", "--sandbox", "workspace-write", "-c", "hooks.Stop=[]",
            "-m", "m1", "-c", "check_for_update_on_startup=false",
        ])
        #expect(LaunchFlags.codexResume(launch: [], threadId: "t", choice: LaunchChoice()) == [])
    }

    @Test func conversationIdsAreLowercaseUUIDs() {
        #expect(LaunchFlags.conversationId("0F8E2C1A-6B1D-4C4E-9A37-5D2F1E8B7C90") == "0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c90")
        #expect(LaunchFlags.conversationId("not-a-uuid") == nil)
        #expect(LaunchFlags.conversationId("{0F8E2C1A-6B1D-4C4E-9A37-5D2F1E8B7C9}") == nil)
    }
}

@Suite struct AgentVersionTests {
    @Test func parsesTheCLIsVersionLines() {
        #expect(AgentVersion.parse("2.1.332 (Claude Code)")?.description == "2.1.332")
        #expect(AgentVersion.parse("codex-cli 0.172.0\n")?.description == "0.172.0")
        #expect(AgentVersion.parse("0.172.0-aarch64-apple-darwin")?.description == "0.172.0")
        #expect(AgentVersion.parse("v1.2") == nil)
        #expect(AgentVersion.parse("1.2.3.4") == nil)
        #expect(AgentVersion.parse("1234567.1.1") == nil)
        #expect(AgentVersion.parse(String(repeating: "1", count: 5_000)) == nil)
    }

    @Test func comparesNumerically() throws {
        let old = try #require(AgentVersion.parse("2.1.99"))
        let new = try #require(AgentVersion.parse("2.1.332"))
        #expect(old < new)
        #expect(!(new < old))
    }
}

@Suite struct LoginScreenTests {
    @Test func claudesLinkIsRead() {
        let screen = """
            Opening browser to sign in…
            If the browser didn't open, visit: https://evil.example.com/x https://claude.ai/oauth/authorize?code=true&x=1
            Paste code here if prompted >
            """
        #expect(LoginScreen.request(agent: .claude, screen: screen)
            == LoginRequest(url: "https://claude.ai/oauth/authorize?code=true&x=1", userCode: nil))
    }

    @Test func codexsLinkAndCodeAreRead() {
        let screen = """
            1. Open this link in your browser and sign in to your account
               https://auth.openai.com/codex/device
            2. Enter this one-time code (expires in 15 minutes)
               AB12-CD345
            """
        #expect(LoginScreen.request(agent: .codex, screen: screen)
            == LoginRequest(url: "https://auth.openai.com/codex/device", userCode: "AB12-CD345"))
        #expect(LoginScreen.request(agent: .codex, screen: "https://auth.openai.com/codex/device") == nil)
    }

    @Test(arguments: [
        "http://claude.ai/x", "https://claude.ai.evil.com/x", "https://user@claude.ai/x", "https://claude.ai:8443/x",
        "https://" + String(repeating: "a", count: 4_100),
    ])
    func otherLinksAreRefused(_ link: String) {
        #expect(!LoginScreen.isAllowed(link, hosts: LoginScreen.claudeHosts))
        #expect(LoginScreen.request(agent: .claude, screen: "visit: " + link) == nil)
    }

    @Test func codesAreChecked() {
        #expect(LoginScreen.isValidCode("abcDEF12_-.~#state99"))
        #expect(!LoginScreen.isValidCode("short"))
        #expect(!LoginScreen.isValidCode("abc def ghi"))
        #expect(!LoginScreen.isValidCode("abcdefgh\n/exit"))
        #expect(!LoginScreen.isValidCode(String(repeating: "a", count: 513)))
    }

    @Test func outcomesAreRecognised() {
        #expect(LoginScreen.outcome(agent: .claude, screen: "Login successful") == .succeeded)
        #expect(LoginScreen.outcome(agent: .codex, screen: "Successfully logged in") == .succeeded)
        #expect(LoginScreen.outcome(agent: .codex, screen: "Login successful") == .waiting)
        #expect(LoginScreen.outcome(agent: .codex, screen: "error: device code login is not enabled for x")
            == .failed("Device code sign-in is turned off in your ChatGPT security settings."))
        #expect(LoginScreen.outcome(agent: .codex, screen: "device auth timed out after 15 minutes")
            == .failed("The sign-in timed out."))
        #expect(LoginScreen.outcome(agent: .claude, screen: "OAuth error: bad") == .failed("The sign-in failed."))
        #expect(LoginScreen.outcome(agent: .claude, screen: "Login failed") == .failed("The sign-in failed."))
        #expect(LoginScreen.command(agent: .claude, executable: "/c") == ["/c", "auth", "login", "--claudeai"])
        #expect(LoginScreen.command(agent: .codex, executable: "/x") == ["/x", "login", "--device-auth"])
    }

    @Test func signInErrorsPerAgent() {
        #expect(SignInErrors.matches(agent: .claude, screen: "Login expired · Please run /login"))
        #expect(SignInErrors.matches(agent: .codex, screen: "Your access token could not be refreshed."))
        #expect(!SignInErrors.matches(agent: .claude, screen: "could not be refreshed"))
        #expect(!SignInErrors.matches(agent: .unknown, screen: "Not logged in"))
    }
}

@Suite struct ClaudeEffortSliderTests {
    @Test func readsTheFooter() {
        #expect(ClaudeEffortSlider.currentLevel(in: "  ◐ medium · /effort  ") == "medium")
        #expect(ClaudeEffortSlider.currentLevel(in: "medium effort") == nil)
        #expect(ClaudeEffortSlider.isOpen("Effort\n low  [medium]  high"))
        #expect(!ClaudeEffortSlider.isOpen("◐ medium · /effort"))
        #expect(!ClaudeEffortSlider.isOpen("nothing here"))
    }

    /// The slider as Claude Code 2.1.332 draws it (live capture, 100 columns).
    static func slider(marker: Int) -> String {
        let track = String(repeating: "─", count: 41)
        let marked = String(track.prefix(marker)) + "▲" + String(track.dropFirst(marker + 1))
        return """
          Effort
                           Faster                             Smarter
                           \(marked)      Ultracode  off
                           low     medium     high     xhigh      max      Tab to toggle
                                          The default effort for this model
          ←/→ to adjust · s to use this session only · Enter to save · Esc to cancel
        """
    }

    @Test(arguments: [(0, "low"), (10, "medium"), (20, "high"), (30, "xhigh"), (40, "max"), (14, "medium"), (26, "xhigh")])
    func readsTheLevelUnderTheSlidersMarker(marker: Int, level: String) {
        #expect(ClaudeEffortSlider.sliderLevel(in: Self.slider(marker: marker)) == level)
    }

    @Test func aScreenWithoutTheMarkerOrTheLabelsHasNoSliderLevel() {
        #expect(ClaudeEffortSlider.sliderLevel(in: "❯ \n ◐ medium · /effort") == nil)
        // The marker with nothing under it, or a label row without "max": not the slider.
        #expect(ClaudeEffortSlider.sliderLevel(in: "──▲──") == nil)
        #expect(ClaudeEffortSlider.sliderLevel(in: "──▲──\nlow medium high xhigh") == nil)
        #expect(ClaudeEffortSlider.sliderLevel(in: "──▲──\n\nlow medium high xhigh max") == nil)
    }

    @Test func theConfirmationLineSaysWhichLevelWasSetForThisSession() {
        let set = "❯ /effort\n  ⎿  Set effort level to high (this session only): Comprehensive implementation\n"
        #expect(ClaudeEffortSlider.confirms("high", in: set))
        #expect(!ClaudeEffortSlider.confirms("low", in: set))
        // Wrapped at a narrow pane.
        #expect(ClaudeEffortSlider.confirms("max", in: "  ⎿  Set effort level to max\n     (this session only): Maximum"))
        // Only the latest line counts: an earlier change is still on the screen.
        #expect(ClaudeEffortSlider.confirms("low", in: set + "❯ /effort\n  ⎿  Set effort level to low (this session only)\n"))
        #expect(!ClaudeEffortSlider.confirms("high", in: set + "  ⎿  Set effort level to low (this session only)\n"))
        // Saved as the default (Enter) is not this session only.
        #expect(!ClaudeEffortSlider.confirms("high", in: "  ⎿  Set effort level to high: Comprehensive"))
        // Without any such line, the footer (older builds) decides.
        #expect(ClaudeEffortSlider.confirms("high", in: "● high · /effort"))
        #expect(!ClaudeEffortSlider.confirms("high", in: "❯ "))
    }
}

@Suite struct HostConfigDefaultsTests {
    private func config(
        agent: AgentKind? = nil, claude: AgentDefaults? = nil, codex: AgentDefaults? = nil
    ) -> HostConfig {
        HostConfig(
            projectRoots: ["~/code"], ntfy: NtfyConfig(server: URL(string: "https://ntfy.sh")!, topic: "t", enabled: false),
            claudePath: "/c", tmuxPath: "/t", defaultAgent: agent, claudeDefaults: claude, codexDefaults: codex)
    }

    @Test func anOlderConfigHasNoDefaults() throws {
        let json = #"{"projectRoots":["~/code"],"ntfy":{"server":"https://ntfy.sh","topic":"t","enabled":false},"claudePath":"/c","tmuxPath":"/t"}"#
        let decoded = try JSONDecoder().decode(HostConfig.self, from: Data(json.utf8))
        #expect(decoded.defaultAgent == nil)
        #expect(decoded.defaults(for: .claude) == AgentDefaults())
        try decoded.validate()
    }

    @Test func defaultsRoundTripAndValidate() throws {
        let value = config(agent: .codex, claude: AgentDefaults(model: "opus[1m]", effort: "high"), codex: AgentDefaults(model: "gpt-6.2-sol"))
        try value.validate()
        let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(value))
        #expect(decoded == value)
        #expect(decoded.defaults(for: .codex) == AgentDefaults(model: "gpt-6.2-sol"))
        #expect(decoded.defaults(for: .claude).effort == "high")
    }

    @Test func badDefaultsAreRefused() {
        #expect(throws: HostConfigError.invalidDefault("defaultAgent")) { try config(agent: .unknown).validate() }
        #expect(throws: HostConfigError.invalidDefault("model")) {
            try config(claude: AgentDefaults(model: "opus; rm -rf")).validate()
        }
        #expect(throws: HostConfigError.invalidDefault("effort")) {
            try config(codex: AgentDefaults(effort: "")).validate()
        }
    }
}

@Suite struct BoundedFileTests {
    @Test func readsOnlySmallRegularFiles() throws {
        let dir = realTemporaryDirectory() + "/mc-bf-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Data("hello".utf8).write(to: URL(fileURLWithPath: dir + "/a"))
        try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: dir + "/a")
        #expect(BoundedFile.read(dir + "/a", limit: 5) == Data("hello".utf8))
        #expect(BoundedFile.read(dir + "/a", limit: 4) == nil)
        #expect(BoundedFile.read(dir + "/link", limit: 10) == nil)
        #expect(BoundedFile.read(dir, limit: 10) == nil)
        #expect(BoundedFile.head(dir + "/a", limit: 2) == Data("he".utf8))
        #expect(BoundedFile.head(dir + "/link", limit: 2) == nil)
        #expect(BoundedFile.head(dir, limit: 2) == nil)
    }
}
