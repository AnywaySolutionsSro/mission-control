import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F3: `.agentscript` fixtures replayed by `ScriptedTransport`, the scripted runtime, and the
/// guard that keeps every test away from the real home.
struct AgentScriptTests {
    static func json(_ text: String) -> Data { Data(text.utf8) }

    /// Every event until `exited`, which ends the stream.
    static func drain(_ stream: AsyncStream<TransportEvent>) async -> [TransportEvent] {
        var seen: [TransportEvent] = []
        for await event in stream { seen.append(event) }
        return seen
    }

    static func lines(_ events: [TransportEvent]) -> [String] {
        events.compactMap { event in
            guard case .line(let data) = event else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func decoded(_ events: [TransportEvent]) throws -> [JSONValue] {
        try lines(events).map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    // MARK: Replay

    @Test func anExpectCapturesAndALaterSendSubstitutes() async throws {
        let script = try AgentScript(jsonLines: """
            {"comment":"handshake"}
            {"expect":{"type":"control_request","request":{"subtype":"initialize"}},"capture":{"rid":"request_id"}}
            {"send":{"type":"control_response","response":{"request_id":"${rid}","session":"${SESSION}","note":"id ${rid} in ${CWD}"}}}
            {"exit":0}
            """, variables: ["SESSION": "s-1", "CWD": "/ws"])
        let transport = ScriptedTransport(script)
        let stream = try transport.start()
        try await transport.write(Self.json(#"{"type":"control_request","request_id":"req_7","request":{"subtype":"initialize"}}"#))
        let events = await Self.drain(stream)
        let sent = try Self.decoded(events)
        #expect(sent == [.object(["type": .string("control_response"), "response": .object([
            "request_id": .string("req_7"), "session": .string("s-1"), "note": .string("id req_7 in /ws"),
        ])])])
        #expect(transport.unmetExpectations.isEmpty)
        #expect(transport.written.first?["request"]?["subtype"]?.stringValue == "initialize")
        #expect(events.last == .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")))
    }

    @Test func aCapturedNumberStaysANumber() async throws {
        let script = try AgentScript(jsonLines: """
            {"expect":{"method":"initialize"},"capture":{"id":"id","first":"params.roots.0"}}
            {"send":{"id":"${id}","result":{"root":"${first}","label":"#${id}"}}}
            """)
        let transport = ScriptedTransport(script)
        let stream = try transport.start()
        try await transport.write(Self.json(#"{"id":0,"method":"initialize","params":{"roots":["/ws"]}}"#))
        _ = await transport.stop(grace: .zero)
        let sent = try Self.decoded(await Self.drain(stream))
        #expect(sent == [.object(["id": .number(0), "result": .object(["root": .string("/ws"), "label": .string("#0")])])])
    }

    @Test func aMismatchIsReportedWithBothLinesAndStopsTheScript() async throws {
        let script = try AgentScript(jsonLines: """
            {"comment":"c"}
            {"expect":{"type":"control_request","request":{"subtype":"initialize"}}}
            {"send":{"type":"never"}}
            """)
        let transport = ScriptedTransport(script)
        let stream = try transport.start()
        await withKnownIssue {
            try await transport.write(Self.json(#"{"type":"user","message":"hi"}"#))
        }
        try await transport.write(Self.json(#"{"type":"control_request","request":{"subtype":"initialize"}}"#))
        _ = await transport.stop(grace: .zero)
        #expect(Self.lines(await Self.drain(stream)).isEmpty)
        #expect(transport.unmetExpectations == [
            #"step 2: expected {"request":{"subtype":"initialize"},"type":"control_request"} got {"message":"hi","type":"user"}"#,
        ])
        #expect(transport.written.count == 2)
    }

    @Test func aWildcardMatchesAnyValueButNotAMissingKey() async throws {
        let script = try AgentScript(jsonLines: """
            {"expect":{"id":"*","params":{"items":[1,"*"]}}}
            {"expect":{"id":"*"}}
            """)
        let transport = ScriptedTransport(script)
        _ = try transport.start()
        try await transport.write(Self.json(#"{"id":{"deep":true},"params":{"items":[1,null],"extra":2}}"#))
        #expect(transport.unmetExpectations == [#"step 2: expected {"id":"*"} never written"#])
        await withKnownIssue {
            try await transport.write(Self.json(#"{"method":"x"}"#))
        }
        #expect(transport.unmetExpectations == [#"step 2: expected {"id":"*"} got {"method":"x"}"#])
    }

    @Test func patternsCompareArraysScalarsAndTypes() {
        let pattern: JSONValue = .array([.number(1), .string("*")])
        #expect(ScriptMatcher.matches(pattern, .array([.number(1), .bool(true)])))
        #expect(!ScriptMatcher.matches(pattern, .array([.number(1)])))
        #expect(!ScriptMatcher.matches(pattern, .array([.number(2), .null])))
        #expect(!ScriptMatcher.matches(pattern, .object([:])))
        #expect(!ScriptMatcher.matches(.object(["a": .null]), .array([])))
        #expect(ScriptMatcher.matches(.null, .null))
        #expect(!ScriptMatcher.matches(.bool(true), .bool(false)))
    }

    @Test func sendRawDeliversBytesUnchanged() async throws {
        let raw = "{\"type\":\"assistant\",  \"broken\": [1,\u{1B}[31m"
        let step = try #require(String(data: try JSONEncoder().encode(raw), encoding: .utf8))
        let script = try AgentScript(jsonLines: #"{"sendRaw":\#(step),"delayMs":25}"# + "\n" + #"{"exit":3}"#)
        let transport = ScriptedTransport(script)
        let events = await Self.drain(try transport.start())
        #expect(events.first == .line(Data(raw.utf8)))
        #expect(events.last == .exited(AgentExit(status: 3, signal: nil, reason: .crashed, stderrTail: "")))
        #expect(transport.virtualElapsed == .milliseconds(25))
    }

    @Test func expectAnyConsumesOneLineAndSignalEndsLast() async throws {
        let script = try AgentScript(jsonLines: """
            {"expectAny":true}
            {"send":{"kind":"${kind}"},"delayMs":10}
            {"oversized":9000000}
            {"signal":9,"stderr":"killed"}
            """)
        let transport = ScriptedTransport(script)
        let stream = try transport.start()
        try await transport.write(Self.json("not json at all"))
        let events = await Self.drain(stream)
        #expect(events.count == 3)
        #expect(events[1] == .oversizedLine(bytes: 9_000_000))
        #expect(events.last == .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "killed")))
        #expect(transport.written == [.string("not json at all")])
        #expect(try Self.decoded(events) == [.object(["kind": .string("${kind}")])])
        #expect(transport.unmetExpectations == ["step 2: unbound variable kind"])
        #expect(await transport.identity() == nil)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Self.json("{}")) }
    }

    @Test func aMissingCaptureFailsTheStep() async throws {
        let script = try AgentScript(jsonLines: #"{"expect":{"type":"user"},"capture":{"rid":"request.id"}}"#)
        let transport = ScriptedTransport(script)
        _ = try transport.start()
        await withKnownIssue {
            try await transport.write(Self.json(#"{"type":"user","request":{"name":"x"}}"#))
        }
        #expect(transport.unmetExpectations == [#"step 1: capture rid: no request.id in {"request":{"name":"x"},"type":"user"}"#])
    }

    // MARK: Lifecycle

    @Test func stopEndsAnIdleScriptOnceAndCountsEveryCall() async throws {
        let transport = ScriptedTransport(try AgentScript(jsonLines: #"{"expect":{"type":"user"}}"#))
        #expect(await transport.stop(grace: .seconds(1)) == ScriptedTransport.requestedExit)
        #expect(await transport.identity() == nil)
        let stream = try transport.start()
        #expect(await transport.identity() == ScriptedTransport.defaultIdentity)
        #expect(throws: TransportFailure.spawnFailed(errno: EBUSY)) { try transport.start() }
        #expect(await transport.stop(grace: .seconds(5)) == ScriptedTransport.requestedExit)
        #expect(await transport.stop(grace: .seconds(5)) == ScriptedTransport.requestedExit)
        #expect(await Self.drain(stream) == [.exited(ScriptedTransport.requestedExit)])
        #expect(transport.stopCalls == 3)
        #expect(transport.unmetExpectations == [#"step 1: expected {"type":"user"} never written"#])
    }

    @Test func aClosedInputRefusesWritesAndTheScriptKeepsItsPlace() async throws {
        let transport = ScriptedTransport(try AgentScript(steps: [.send(.object(["a": .number(1.5)]), delayMs: 0), .expectAny(capture: [:])]))
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Self.json("{}")) }
        #expect(transport.unmetExpectations == ["step 1: not reached"])
        let stream = try transport.start()
        await transport.closeInput()
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Self.json("{}")) }
        #expect(transport.unmetExpectations == ["step 2: expected a line, none written"])
        _ = await transport.stop(grace: .zero)
        #expect(try Self.decoded(await Self.drain(stream)) == [.object(["a": .number(1.5)])])
    }

    @Test func linesAfterTheEndAreRecordedOnly() async throws {
        let transport = ScriptedTransport(AgentScript(steps: [.comment("nothing")]))
        _ = try transport.start()
        try await transport.write(Self.json(#"{"x":[true,null]}"#))
        #expect(transport.written == [.object(["x": .array([.bool(true), .null])])])
        #expect(transport.writtenRaw == [Self.json(#"{"x":[true,null]}"#)])
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func anIdleScriptEndsWhenItsInputCloses() async throws {
        let transport = ScriptedTransport(AgentScript(steps: [.send(.object(["ready": .bool(true)]), delayMs: 0)]))
        let stream = try transport.start()
        await transport.closeInput()
        #expect(await Self.drain(stream) == [.line(Data(#"{"ready":true}"#.utf8)), .exited(ScriptedTransport.idleExit)])
        #expect(await transport.stop(grace: .zero) == ScriptedTransport.idleExit)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aMismatchCanStayOutOfTheTestsIssues() async throws {
        let transport = ScriptedTransport(AgentScript(steps: [.expect(.object(["a": .number(1)]), capture: [:])]), recordsIssues: false)
        _ = try transport.start()
        try await transport.write(Self.json(#"{"a":2}"#))
        #expect(transport.unmetExpectations == [#"step 1: expected {"a":1} got {"a":2}"#])
    }

    @Test func aDoubledDollarIsALiteral() async throws {
        let script = try AgentScript(jsonLines: #"{"send":{"text":"$${SESSION} is ${SESSION}","whole":"$${SESSION}"}}"#, variables: ["SESSION": "s-1"])
        let transport = ScriptedTransport(script)
        let stream = try transport.start()
        _ = await transport.stop(grace: .zero)
        #expect(try Self.decoded(await Self.drain(stream)) == [.object([
            "text": .string("${SESSION} is s-1"), "whole": .string("${SESSION}"),
        ])])
        #expect(ScriptValues.substitute("a$${b", [:]) == ("a${b", []))
        #expect(ScriptValues.substitute("open ${never", [:]) == ("open ${never", []))
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aStartFailureIsThrownAndNothingRuns() async {
        let transport = ScriptedTransport(AgentScript(steps: []), startFailure: .notExecutable("/fake/claude"))
        #expect(throws: TransportFailure.notExecutable("/fake/claude")) { try transport.start() }
        #expect(await transport.identity() == nil)
    }

    // MARK: Format

    @Test(arguments: [
        ("", "line 1: not a JSON object"),
        ("[1]", "line 1: not a JSON object"),
        ("{}", "line 1: no action"),
        (#"{"send":{},"exit":0}"#, "line 1: more than one action: exit, send"),
        (#"{"send":{},"bogus":1}"#, "line 1: unknown key bogus"),
        (#"{"send":{},"capture":{"a":"b"}}"#, "line 1: capture only follows expect or expectAny"),
        (#"{"exit":0,"delayMs":1}"#, "line 1: delayMs only goes with send, sendRaw or oversized"),
        (#"{"send":{},"delayMs":-1}"#, "line 1: delayMs must be an integer from 0 to 600000"),
        (#"{"send":{},"delayMs":1.5}"#, "line 1: delayMs must be an integer from 0 to 600000"),
        (#"{"comment":1}"#, "line 1: comment must be a string"),
        (#"{"sendRaw":{}}"#, "line 1: sendRaw must be a string"),
        (#"{"expectAny":false}"#, "line 1: expectAny must be true"),
        (#"{"expect":{},"capture":[]}"#, "line 1: capture must map names to paths"),
        (#"{"expect":{},"capture":{"a b":"x"}}"#, "line 1: capture must map names to paths"),
        (#"{"expect":{},"capture":{"a":""}}"#, "line 1: capture must map names to paths"),
        (#"{"expect":{},"capture":{"a":1}}"#, "line 1: capture must map names to paths"),
        (#"{"exit":256}"#, "line 1: exit must be an integer from 0 to 255"),
        (#"{"exit":"0"}"#, "line 1: exit must be an integer from 0 to 255"),
        (#"{"signal":0}"#, "line 1: signal must be HUP (1), INT (2), KILL (9) or TERM (15)"),
        (#"{"signal":3}"#, "line 1: signal must be HUP (1), INT (2), KILL (9) or TERM (15)"),
        (#"{"signal":"9"}"#, "line 1: signal must be HUP (1), INT (2), KILL (9) or TERM (15)"),
        (#"{"send":{"x":NaN}}"#, "line 1: not a JSON object"),
        (#"{"oversized":0}"#, "line 1: oversized must be an integer from 1 to 1073741824"),
        (#"{"exit":0,"stderr":5}"#, "line 1: stderr must be a string"),
        (#"{"send":{},"stderr":"x"}"#, "line 1: stderr only goes with exit or signal"),
        ("{\"comment\":\"a\"}\n\n{\"exit\":0}", "line 2: not a JSON object"),
        ("{\"exit\":0}\n{\"comment\":\"after\"}", "line 2: nothing may follow exit or signal"),
    ])
    func aMalformedScriptIsRefusedWithItsLine(text: String, message: String) {
        #expect(throws: AgentScriptError.invalid(message)) { try AgentScript(jsonLines: text) }
    }

    @Test func aTrailingNewlineIsAllowedAndStepsKeepTheirLines() throws {
        let script = try AgentScript(jsonLines: "{\"comment\":\"a\"}\n{\"exit\":0}\n")
        #expect(script.steps == [.comment("a"), .exit(0, stderr: "")])
    }

    @Test func variablesStartFromTheDefaults() throws {
        #expect(AgentScript(steps: []).variables == AgentScript.defaultVariables)
        let script = AgentScript(steps: [], variables: ["SESSION": "s-9", "X": "y"])
        #expect(script.variables["SESSION"] == "s-9"); #expect(script.variables["X"] == "y")
        #expect(script.variables["CWD"] == AgentScript.defaultVariables["CWD"])
    }

    // MARK: Fixtures

    /// Every `.agentscript` under the fixture folder, as `claude/handshake`.
    static func fixtureNames() throws -> [String] {
        let folder = AgentScript.fixtureFolder.path
        let files = try #require(FileManager.default.subpaths(atPath: folder))
        return files.filter { $0.hasSuffix(".agentscript") }.map { String($0.dropLast(".agentscript".count)) }.sorted()
    }

    @Test func everyFixtureParses() throws {
        let names = try Self.fixtureNames()
        #expect(names.contains("claude/handshake")); #expect(names.contains("codex/handshake"))
        for name in names {
            let script = try AgentScript(fixture: name)
            #expect(!script.steps.isEmpty, "\(name) is empty")
            #expect(AgentScript.fixture(name).steps == script.steps)
        }
    }

    @Test func aMissingFixtureIsAnError() {
        #expect(throws: AgentScriptError.unreadable("nope/missing")) { try AgentScript(fixture: "nope/missing") }
        #expect(throws: AgentScriptError.unreadable("../README")) { try AgentScript(fixture: "../README") }
        withKnownIssue { #expect(AgentScript.fixture("nope/missing").steps.isEmpty) }
    }

    /// What a recording leaks if nobody redacts it. Placeholder uuids are
    /// `00000000-0000-4000-8000-…`; any other uuid came from a real session.
    static let personalPatterns: [(String, String)] = [
        ("@", "an email"), ("/Users/", "a user folder"), ("/home/", "a user folder"), ("/var/folders", "a temporary folder"),
        (#"[A-Za-z0-9-]+\.local\b"#, "a host name"), (#"\b(org|user)[-_](?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{10,}"#, "an account id"),
        (#"(?i)token"\s*:\s*"[^"<]"#, "a token"), (#"\bsk-[A-Za-z0-9]"#, "a key"),
        (#"(?i)\b(?!00000000-0000-4000-8000-)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#, "a recorded uuid"),
    ]

    @Test func fixturesNameNoPersonalData() throws {
        let names = try Self.fixtureNames()
        #expect(names.count >= 2)
        for name in names {
            let url = AgentScript.fixtureFolder.appendingPathComponent(name + ".agentscript")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains(NSHomeDirectory()), "\(name) names the real home")
            for (pattern, what) in Self.personalPatterns {
                #expect(text.range(of: pattern, options: .regularExpression) == nil, "\(name) holds \(what)")
            }
        }
    }

    @Test func thePersonalDataScanCatchesEachKind() {
        let leaks = [
            "a@b.example", "/Users/x", "/home/x", "/var/folders/ab", "Studio.local", "user-sGs0gnPT81gqDsZ3b", "org_ABCdef123456",
            #"{"token": "abc"}"#, "sk-live", "c74b48ff-ab1b-4236-a168-2da670c81cb8",
        ]
        for leak in leaks {
            #expect(Self.personalPatterns.contains { leak.range(of: $0.0, options: .regularExpression) != nil }, "\(leak)")
        }
        let clean = [#"{"token": "<redacted>"}"#, "00000000-0000-4000-8000-0000000000a1", "user_question", "/tmp/octopod-scripted"]
        for text in clean {
            #expect(!Self.personalPatterns.contains { text.range(of: $0.0, options: .regularExpression) != nil }, "\(text)")
        }
    }

    @Test func theClaudeHandshakeReplays() async throws {
        let transport = ScriptedTransport(try AgentScript(fixture: "claude/handshake", variables: ["SESSION": "sid-1", "CWD": "/ws"]))
        let stream = try transport.start()
        try await transport.write(Self.json(#"{"type":"control_request","request_id":"req_1","request":{"subtype":"initialize"}}"#))
        try await transport.write(Self.json(#"{"type":"user","message":{"role":"user","content":"hi"}}"#))
        let events = await Self.drain(stream)
        let sent = try Self.decoded(events)
        let response = try #require(sent.first { $0["type"] == "control_response" })
        #expect(response["response"]?["request_id"] == "req_1")
        #expect(response["response"]?["response"]?["claude_code_version"] == "2.1.332")
        #expect(response["response"]?["response"]?["account"]?["subscriptionType"] == "Claude Ultra")
        let initMessage = try #require(sent.first { $0["subtype"] == "init" })
        #expect(initMessage["session_id"] == "sid-1"); #expect(initMessage["cwd"] == "/ws")
        #expect(initMessage["apiKeySource"] == "none")
        #expect(events.last == .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")))
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func theCodexHandshakeReplays() async throws {
        let transport = ScriptedTransport(try AgentScript(fixture: "codex/handshake", variables: ["SESSION": "thr-1", "CWD": "/ws"]))
        let stream = try transport.start()
        for line in [
            #"{"id":0,"method":"initialize","params":{"clientInfo":{"name":"octopod"},"capabilities":{"experimentalApi":true}}}"#,
            #"{"method":"initialized"}"#,
            #"{"id":1,"method":"account/read","params":{"refreshToken":false}}"#,
            #"{"id":2,"method":"thread/start","params":{"cwd":"/ws","sandbox":"read-only","approvalPolicy":"on-request"}}"#,
        ] { try await transport.write(Self.json(line)) }
        _ = await transport.stop(grace: .zero)
        let sent = try Self.decoded(await Self.drain(stream))
        #expect(sent.first { $0["id"] == .number(1) }?["result"]?["account"]?["type"] == "chatgpt")
        let thread = try #require(sent.first { $0["id"] == .number(2) })
        #expect(thread["result"]?["thread"]?["id"] == "thr-1"); #expect(thread["result"]?["cwd"] == "/ws")
        #expect(thread["result"]?["sandbox"]?["type"] == "readOnly")
        #expect(transport.unmetExpectations.isEmpty)
    }
}

/// The guard every scripted spawn passes, and the runtime that applies it.
struct ScriptedRuntimeTests {
    static let home = "/Users/someone"
    static func spec(
        executable: String = "/fake/bin/claude", arguments: [String] = [], environment: [String: String] = [:], cwd: String = "/ws"
    ) -> TransportSpec {
        // `isDirectory:` given, so building the URL never stats the path (it may be the real home).
        TransportSpec(
            executable: URL(fileURLWithPath: executable, isDirectory: false), arguments: arguments, environment: environment,
            workingDirectory: URL(fileURLWithPath: cwd, isDirectory: true))
    }

    static func launch(agent: AgentKind = .claude, executable: String = "/fake/bin/claude", extra: [String] = []) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: "s", agent: agent, executable: URL(fileURLWithPath: executable, isDirectory: false),
            workingDirectory: URL(fileURLWithPath: "/ws", isDirectory: true),
            conversation: .new(id: "c1"), mode: .rules, model: nil, effort: nil, extraDirectories: extra, folderTrusted: true,
            environment: ["PATH": "/usr/bin:/bin"])
    }

    // MARK: HomeGuard

    /// The path is computed, never created or read: the guard resolves no symlink inside
    /// the real home.
    @Test func theGuardTripsOnTheRealCodexHome() {
        let real = NSHomeDirectory() + "/.codex"
        withKnownIssue {
            HomeGuard.assertIsolated(Self.spec(environment: ["CODEX_HOME": real]))
        }
        withKnownIssue {
            HomeGuard.assertIsolated(Self.launch(executable: real + "/bin/codex"))
        }
        HomeGuard.assertIsolated(Self.spec())
        HomeGuard.assertIsolated(Self.launch())
    }

    @Test func theGuardNamesEveryPlaceThatReachesTheHome() {
        let spec = Self.spec(
            executable: Self.home + "/.claude/local/claude",
            arguments: ["--settings", "~/.CLAUDE/settings.json", "--plain"],
            environment: [
                "PATH": "/usr/bin:/Users/someone/.codex/bin", "CODEX_HOME": "/Users/someone/x/../.codex",
                "DATA": "--dir=/Users/someone/Library/Application Support/Octopod/db", "LANG": "en_US.UTF-8",
                "NEAR": "/Users/someone/.codexify", "HOME": "/Users/someone",
                "INLINE": #"{"dir":"/Users/someone/.codex","x":1}"#, "XDG_CONFIG_HOME": "/Users/someone/.config",
            ],
            cwd: Self.home + "/Library/Application Support/Octopod")
        #expect(HomeGuard.violations(spec, homes: [Self.home]) == [
            "executable /Users/someone/.claude/local/claude",
            "working directory /Users/someone/Library/Application Support/Octopod",
            "argument ~/.CLAUDE/settings.json",
            "environment CODEX_HOME=/Users/someone/x/../.codex",
            "environment DATA=--dir=/Users/someone/Library/Application Support/Octopod/db",
            "environment HOME=/Users/someone",
            #"environment INLINE={"dir":"/Users/someone/.codex","x":1}"#,
            "environment PATH=/usr/bin:/Users/someone/.codex/bin",
            "environment XDG_CONFIG_HOME=/Users/someone/.config",
        ])
        #expect(HomeGuard.violations(Self.spec(), homes: [Self.home]).isEmpty)
        #expect(HomeGuard.violations(Self.launch(extra: ["/Users/someone/.claude/projects"]), homes: [Self.home]) == [
            "extra directory /Users/someone/.claude/projects",
        ])
    }

    /// A relative value is read against the working directory, and the home itself is no
    /// working directory; a home variable outside the home is fine.
    @Test func theGuardReadsRelativeValuesAndTheHomeAsWorkingDirectory() {
        let spec = Self.spec(
            arguments: [".codex/config.toml", "notes.txt"], environment: ["CODEX_HOME": "/tmp/octopod-test/codex"], cwd: Self.home)
        #expect(HomeGuard.violations(spec, homes: [Self.home]) == [
            "working directory /Users/someone", "argument .codex/config.toml",
        ])
        let nested = Self.spec(arguments: ["../../.claude"], cwd: Self.home + "/code/project")
        #expect(HomeGuard.violations(nested, homes: [Self.home]) == ["argument ../../.claude"])
    }

    @Test func homeVariablesReadPlainWordsAsFoldersAndJSONMayEscapeSlashes() {
        let plain = Self.spec(environment: ["XDG_CONFIG_HOME": "config", "LANG": "config"], cwd: Self.home)
        #expect(HomeGuard.violations(plain, homes: [Self.home]) == [
            "working directory /Users/someone", "environment XDG_CONFIG_HOME=config",
        ])
        let escaped = Self.spec(arguments: [#"{"dir":"\/Users\/someone\/.codex"}"#, #"{"dir":"\/Users\/someone\/.codexify"}"#])
        #expect(HomeGuard.violations(escaped, homes: [Self.home]) == [#"argument {"dir":"\/Users\/someone\/.codex"}"#])
    }

    @Test func pathsAreFoldedWithoutTheFileSystem() {
        #expect(HomeScan.folded("/a/./b/../c//d/") == "/a/c/d")
        #expect(HomeScan.folded("/../..") == "/")
        #expect(HomeScan.normalized("/Users/X/./.CODEX") == "/users/x/.codex")
        #expect(HomeScan.folded("/System/Volumes/Data/Users/x") == "/Users/x")
        #expect(HomeScan.folded("/system/VOLUMES/data") == "/")
        #expect(HomeScan.folded("/System/Volumes/Preboot/x") == "/System/Volumes/Preboot/x")
    }

    /// The data volume's firmlinked spelling of the home is the home: caught, and never read.
    @Test func theFirmlinkedSpellingOfTheHomeIsTheHome() {
        let firmlinked = "/System/Volumes/Data" + Self.home
        let spec = Self.spec(
            executable: firmlinked + "/.codex/bin/codex", arguments: ["/system/volumes/data/users/someone/.claude/x"],
            environment: ["CODEX_HOME": firmlinked + "/elsewhere"], cwd: firmlinked)
        #expect(HomeGuard.violations(spec, homes: [Self.home]) == [
            "executable /System/Volumes/Data/Users/someone/.codex/bin/codex",
            "working directory /System/Volumes/Data/Users/someone",
            "argument /system/volumes/data/users/someone/.claude/x",
            "environment CODEX_HOME=/System/Volumes/Data/Users/someone/elsewhere",
        ])
    }

    /// The guard never looks inside a home: with protected folders that cannot be read (no
    /// permission, a symlink loop) or that do not exist at all, it runs and finds the same.
    @Test func theGuardFindsTheSameWhetherTheProtectedFoldersExistOrNot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("homeguard-\(UUID().uuidString)")
        let real = root.appendingPathComponent("home").path
        let missing = root.appendingPathComponent("nowhere").path
        try FileManager.default.createDirectory(atPath: real + "/.codex/bin", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: real + "/.claude", withDestinationPath: real + "/.claude")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: real + "/.codex")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real + "/.codex")
            try? FileManager.default.removeItem(at: root)
        }
        func spec(_ home: String) -> TransportSpec {
            Self.spec(
                executable: home + "/.codex/bin/codex", arguments: ["~/.claude/x", ".codex/y"],
                environment: ["CODEX_HOME": home + "/.codex", "PATH": "/usr/bin:" + home + "/.claude/local"], cwd: home)
        }
        let found = HomeGuard.violations(spec(real), homes: [real])
        let foundMissing = HomeGuard.violations(spec(missing), homes: [missing])
        #expect(found.count == 6)
        #expect(found.map { $0.replacingOccurrences(of: real, with: "HOME") }
            == foundMissing.map { $0.replacingOccurrences(of: missing, with: "HOME") })
    }

    /// A symlink outside the home is followed, up to the home and no further.
    @Test func aLinkOutsideTheHomeIntoAProtectedFolderIsCaught() throws {
        // realpath, not resolvingSymlinksInPath, which drops `/private` from `/private/var`.
        let temp = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temp) }
        let root = URL(fileURLWithPath: String(cString: temp), isDirectory: true)
            .appendingPathComponent("homeguard-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home").path
        let link = root.appendingPathComponent("innocent").path
        try FileManager.default.createDirectory(atPath: root.path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home + "/.codex")
        let chained = root.appendingPathComponent("chained").path
        try FileManager.default.createSymbolicLink(atPath: chained, withDestinationPath: "innocent/../innocent")
        let spec = Self.spec(arguments: [link + "/config.toml", chained, root.path + "/plain"])
        #expect(HomeGuard.violations(spec, homes: [home]) == ["argument \(link)/config.toml", "argument \(chained)"])
    }

    @Test func theRealHomesIncludeTheAccountsHome() {
        #expect(HomeGuard.realHomes.contains(NSHomeDirectory()))
        #expect(!HomeGuard.realHomes.isEmpty)
    }

    // MARK: Runtime

    @Test func theRuntimePicksTheScriptByExecutableAndRecordsEverySpawn() async throws {
        let script = AgentScript(steps: [.send(.object(["hello": .bool(true)]), delayMs: 0)])
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: ["claude": script], clock: { date })
        #expect(runtime.clock() == date)
        let transport = runtime.makeTransport(Self.spec())
        let stream = try transport.start()
        _ = await transport.stop(grace: .zero)
        _ = await transport.stop(grace: .zero)
        #expect(await AgentScriptTests.drain(stream) == [
            .line(Data(#"{"hello":true}"#.utf8)), .exited(ScriptedTransport.requestedExit),
        ])
        #expect(recorder.transportSpecs == [Self.spec()])
        #expect(recorder.transports.count == 1); #expect(recorder.transport === recorder.transports.last)
        #expect(recorder.stops == 2)
        #expect(runtime.makeSession(Self.launch(), runtime.makeTransport) == nil)
        #expect(recorder.specs == [Self.launch()])
    }

    @Test func aSpawnWithoutAScriptIsAnIssueAndEndsAtOnce() async throws {
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: [:], clock: { .distantPast })
        var made: (any AgentTransport)?
        withKnownIssue { made = runtime.makeTransport(Self.spec(executable: "/fake/bin/codex")) }
        let transport = try #require(made)
        #expect(await AgentScriptTests.drain(try transport.start()) == [
            .exited(AgentExit(status: 127, signal: nil, reason: .crashed, stderrTail: "no script")),
        ])
        #expect(recorder.transports.count == 1)
        #expect(recorder.transport?.unmetExpectations.isEmpty == true)
    }

    @Test func aDriverIsBuiltOverTheScriptedTransport() async throws {
        let script = AgentScript(steps: [.comment("idle")])
        let (runtime, recorder) = ScriptedRuntime.runtime(
            scripts: ["codex": script], clock: { .distantPast },
            drivers: [.codex: { launch, makeTransport in
                _ = makeTransport(TransportSpec(
                    executable: launch.executable, arguments: ["app-server"], environment: launch.environment,
                    workingDirectory: launch.workingDirectory))
                return nil
            }])
        #expect(runtime.makeSession(Self.launch(agent: .codex, executable: "/fake/bin/codex"), runtime.makeTransport) == nil)
        #expect(runtime.makeSession(Self.launch(agent: .claude), runtime.makeTransport) == nil)
        #expect(recorder.specs.map(\.agent) == [.codex, .claude])
        #expect(recorder.transportSpecs.map(\.arguments) == [["app-server"]])
        withKnownIssue {
            _ = runtime.makeSession(Self.launch(executable: NSHomeDirectory() + "/.claude/local/claude"), runtime.makeTransport)
        }
    }
}
