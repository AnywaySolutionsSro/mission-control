import Foundation
import Testing
@testable import MCProtocol

/// Plain JSON (dates as numbers), for hand-written lines.
private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

/// A line as the wire carries it (`json(_:)`'s output, edited).
private func decodeLine<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try LineCodec.decode(type, from: Data(json.utf8))
}

private func roundTrip<T: Codable>(_ value: T) throws -> T {
    try LineCodec.decode(T.self, from: try LineCodec.encode(value).dropLast())
}

private func json<T: Encodable>(_ value: T) throws -> String {
    String(decoding: try LineCodec.encode(value).dropLast(), as: UTF8.self)
}

/// F1: the wire types of structured sessions (protocol version 3). New fields are optional
/// on decode, and a value this version does not know reads as the neutral one.
struct StructuredWireTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let uuid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    // MARK: Modes, drive, session

    @Test func planModeRoundTripsAndUnknownModeAsks() throws {
        #expect(try decode(PermissionMode.self, "\"plan\"") == .plan)
        #expect(try decode(PermissionMode.self, "\"future\"") == .rules)
        #expect(PermissionMode.allCases == [.rules, .acceptEdits, .plan, .bypass])
    }

    @Test func sessionInfoFromAnOlderHostHasNoDrive() throws {
        let old = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":0,"task":null}"#
        let info = try decode(SessionInfo.self, old)
        #expect(info.drive == nil); #expect(info.restriction == nil)
        #expect(!(try json(info)).contains("drive"))
        #expect(!(try json(info)).contains("restriction"))
    }

    @Test func aSessionCarriesItsDriveAndRestriction() throws {
        let info = Fixtures.session.with(drive: .terminal).with(restriction: .untrustedFolder)
        #expect(info.drive == .terminal); #expect(info.restriction == .untrustedFolder)
        #expect(try roundTrip(info) == info)
        #expect(try json(info).contains(#""drive":"terminal""#))
        #expect(try json(info).contains(#""restriction":"untrustedFolder""#))
        #expect(info.with(drive: nil).with(restriction: nil) == Fixtures.session)
    }

    @Test func everyOtherChangeKeepsTheDriveAndRestriction() {
        let info = Fixtures.session.with(drive: .structured).with(restriction: .untrustedFolder)
        let changed = [
            info.with(status: .idle, lastActivity: Self.date), info.with(needsTerminal: true),
            info.with(backgroundTasks: []), info.with(trustPrompt: .folder), info.with(title: "t"),
            info.with(model: "m", contextUsedPercent: 1, costUSD: 2),
        ]
        #expect(changed.allSatisfy { $0.drive == .structured && $0.restriction == .untrustedFolder })
    }

    @Test func anUnknownDriveIsStructuredAndAnUnknownRestrictionIsNone() throws {
        #expect(try decode(SessionDrive.self, "\"hologram\"") == .structured)
        #expect(try decode(SessionDrive.self, "\"terminal\"") == .terminal)
        let odd = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":0,"drive":7,"restriction":"quarantine"}"#
        let info = try decode(SessionInfo.self, odd)
        #expect(info.drive == nil); #expect(info.restriction == nil)
        let newer = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":0,"drive":"warp"}"#
        #expect(try decode(SessionInfo.self, newer).drive == .structured)
    }

    /// A known trust question decodes; an unknown or malformed one reads as none.
    @Test func aSessionsTrustPromptDecodesOnlyWhenKnown() throws {
        let base = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":0"#
        #expect(try decode(SessionInfo.self, base + #","trustPrompt":"folder"}"#).trustPrompt == .folder)
        #expect(try decode(SessionInfo.self, base + #","trustPrompt":"hooks"}"#).trustPrompt == .hooks)
        #expect(try decode(SessionInfo.self, base + #","trustPrompt":"network"}"#).trustPrompt == nil)
        #expect(try decode(SessionInfo.self, base + #","trustPrompt":3}"#).trustPrompt == nil)
        #expect(try decode(SessionInfo.self, base + "}").trustPrompt == nil)
    }

    // MARK: Decisions, questions, forms

    @Test func anUnknownScopeIsTheNarrowestOne() throws {
        #expect(try decode(DecisionScope.self, "\"session\"") == .session)
        #expect(try decode(DecisionScope.self, "\"forever\"") == .once)
    }

    @Test func aDecisionCarriesItsPlanFormAndScopeOffer() throws {
        let form = FormPrompt(
            message: "Sign in", fields: [
                FormField(key: "name", label: "Name", kind: .text, required: true),
                FormField(key: "age", label: "Age", kind: .number, required: false),
                FormField(key: "ok", label: "OK", kind: .boolean, required: false),
                FormField(key: "size", label: "Size", kind: .choice(["s", "m"]), required: true),
            ], url: "https://example.com/auth")
        let record = DecisionRecord(
            id: Self.uuid, sessionId: "s", requestId: "r", toolName: "ExitPlanMode", headline: "Plan", detail: "",
            status: .pending, decidedBy: nil, reason: nil, createdAt: Self.date, decidedAt: nil,
            plan: "# Plan", form: form, offersSessionScope: true)
        #expect(try roundTrip(record) == record)
        #expect(try roundTrip(form) == form)
        let asked = record.with(question: QuestionPrompt(items: []))
        #expect(asked.plan == "# Plan"); #expect(asked.form == form); #expect(asked.offersSessionScope)
    }

    @Test func aDecisionCarriesItsNotesAndAnOlderHostsHasNone() throws {
        let record = DecisionRecord(
            id: Self.uuid, sessionId: "s", requestId: "r", toolName: "Bash", headline: "Bash: make", detail: "make",
            status: .pending, decidedBy: nil, reason: nil, createdAt: Self.date, decidedAt: nil,
            notes: ["in background", "timeout 600 s"])
        #expect(try roundTrip(record) == record)
        #expect(try json(record).contains(#""notes":["in background","timeout 600 s"]"#))
        #expect(record.with(question: nil).notes == ["in background", "timeout 600 s"])
        let old = try decodeLine(DecisionRecord.self, try json(Fixtures.decision).replacingOccurrences(of: #","notes":[]"#, with: ""))
        #expect(old.notes.isEmpty && old == Fixtures.decision)
        let odd = try json(Fixtures.decision).replacingOccurrences(of: #""notes":[]"#, with: #""notes":"in background""#)
        #expect(try decodeLine(DecisionRecord.self, odd).notes.isEmpty)
    }

    @Test func aDecisionFromAnOlderHostHasNoPlanFormOrScopeOffer() throws {
        let old = try decodeLine(DecisionRecord.self, try json(Fixtures.decision)
            .replacingOccurrences(of: #","offersSessionScope":false"#, with: ""))
        #expect(old == Fixtures.decision)
        #expect(old.plan == nil); #expect(old.form == nil); #expect(!old.offersSessionScope)
        let odd = try json(Fixtures.decision).dropLast() + #","plan":7,"form":"x","offersSessionScope":"yes"}"#
        #expect(try decodeLine(DecisionRecord.self, String(odd)) == Fixtures.decision)
    }

    @Test func aQuestionCanBeSecretAndCarryItsId() throws {
        let item = QuestionItem(question: "Token?", header: "", options: [], multiSelect: false, secret: true, id: "q1")
        #expect(try roundTrip(item) == item)
        let old = try decode(QuestionItem.self, #"{"question":"Q","header":"H","options":[],"multiSelect":true}"#)
        #expect(old == QuestionItem(question: "Q", header: "H", options: [], multiSelect: true))
        #expect(!old.secret); #expect(old.id == nil)
        let odd = try decode(QuestionItem.self, #"{"question":"Q","header":"H","options":[],"multiSelect":true,"secret":"no","id":4}"#)
        #expect(odd == old)
    }

    // MARK: Timeline

    /// N2 (R25): an append round-trips, and an older client skips it as a message it does
    /// not know (`decodeKnown`); the host sends it only to a client that announced it.
    @Test func anAppendRoundTripsAndAnOlderClientSkipsIt() throws {
        let append = ServerMessage.timelineAppend(sessionId: "s", itemId: "m", offset: 5, text: " world")
        #expect(try roundTrip(append) == append)
        #expect(try json(append) == #"{"timelineAppend":{"itemId":"m","offset":5,"sessionId":"s","text":" world"}}"#)
        let newer = Data(#"{"timelineSplice":{"sessionId":"s"}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: newer) == nil)
        #expect(ClientFeature.current.isSuperset(of: [.timelineAppend, .lineParts, .adaptiveAck]))
        #expect(ClientFeature.named(in: ["timelineAppend", "lineParts"]) == [.timelineAppend, .lineParts])
    }

    @Test func noticeItemsRoundTripAndOlderKindsStillDecode() throws {
        let item = TimelineItem(id: "n1", at: .init(timeIntervalSince1970: 1), kind: .notice(text: "Interrupted"))
        #expect(try roundTrip(item) == item)
        #expect(try decode(TimelineItem.Kind.self, #"{"kind":"hologram"}"#) == .unknown)
        #expect(try json(item.kind) == #"{"kind":"notice","text":"Interrupted"}"#)
    }

    @Test func aToolCallCarriesItsParentAndWhetherTheUserEditedIt() throws {
        let call = ToolCall(toolUseId: "t1", name: "Edit", summary: "x", status: .succeeded, parentToolUseId: "t0", userModified: true)
        #expect(try roundTrip(call) == call)
        let old = try decode(ToolCall.self, #"{"toolUseId":"t1","name":"Edit","summary":"x","status":"running"}"#)
        #expect(old.parentToolUseId == nil); #expect(old.userModified == nil)
        let odd = try decode(
            ToolCall.self, #"{"toolUseId":"t1","name":"Edit","summary":"x","status":"running","parentToolUseId":1,"userModified":"y"}"#)
        #expect(odd == old)
    }

    @Test func aSubagentCallCarriesItsTokensAndAnOlderOrHostileOneHasNone() throws {
        let call = ToolCall(toolUseId: "t1", name: "Agent", summary: "x", status: .running, tokens: 9_000)
        #expect(try roundTrip(call) == call)
        #expect(try json(call).contains(#""tokens":9000"#))
        #expect(try !json(ToolCall(toolUseId: "t1", name: "Agent", summary: "x", status: .running)).contains("tokens"))
        #expect(ToolCall(toolUseId: "t1", name: "Agent", summary: "x", status: .running, tokens: -1).tokens == nil)
        for raw in ["-3", "1e300", #""lots""#, "2.5", String(TokenCount.max + 1)] {
            let odd = try decode(
                ToolCall.self, #"{"toolUseId":"t1","name":"Agent","summary":"x","status":"running","tokens":"# + raw + "}")
            #expect(odd.tokens == nil)
            #expect(odd.name == "Agent")
        }
    }

    // MARK: Messages

    @Test func sendTextWithoutTheNewFieldsDecodes() throws {
        let message = try decode(ClientMessage.self, #"{"sendText":{"sessionId":"s","text":"hi"}}"#)
        #expect(message == .sendText(sessionId: "s", text: "hi", clientId: nil, mentions: nil, queue: nil))
        #expect(try json(ClientMessage.sendText(sessionId: "s", text: "hi")) == #"{"sendText":{"sessionId":"s","text":"hi"}}"#)
    }

    @Test func decideWithoutTheNewFieldsDecodes() throws {
        let old = #"{"decide":{"id":"11111111-2222-3333-4444-555555555555","verdict":"allow"}}"#
        #expect(try decode(ClientMessage.self, old) == .decide(
            id: Self.uuid, verdict: .allow, message: nil, proof: nil, scope: nil, form: nil, switchMode: nil))
        #expect(try json(ClientMessage.decide(id: Self.uuid, verdict: .allow, message: nil)) == old)
    }

    @Test func theNewClientMessagesRoundTrip() throws {
        let messages: [ClientMessage] = [
            .sendText(
                sessionId: "s", text: "look at @a.swift", clientId: Self.uuid,
                mentions: [Mention(kind: .file, name: "a.swift", path: "Sources/a.swift")], queue: true),
            .decide(
                id: Self.uuid, verdict: .allow, message: nil, proof: nil, scope: .session,
                form: ["name": .string("x")], switchMode: .acceptEdits),
            .runCommand(sessionId: "s", command: .compact(instructions: "short")),
            .setSessionMode(sessionId: "s", mode: .plan),
            .searchFiles(sessionId: "s", query: "mod", requestId: Self.uuid),
            .openInTerminal(sessionId: "s", interrupt: true),
            .returnFromTerminal(sessionId: "s"),
            .returnFromTerminal(sessionId: "s", proof: PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data([1, 2, 3]))),
            .cancelInput(sessionId: "s", clientId: Self.uuid),
        ]
        for message in messages {
            #expect(try roundTrip(message) == message)
        }
    }

    @Test func theNewServerMessagesRoundTrip() throws {
        let messages: [ServerMessage] = [
            .sessionCatalog(Self.catalog),
            .fileMatches(sessionId: "s", requestId: Self.uuid, items: [FileMatch(path: "Sources", isDirectory: true)]),
            .commandOutput(sessionId: "s", command: .mcpList, output: .mcp(Self.catalog.mcp)),
            .inputState(sessionId: "s", clientId: Self.uuid, state: .delivered),
        ]
        for message in messages {
            #expect(try roundTrip(message) == message)
        }
    }

    @Test func anOlderPeerSkipsTheNewMessages() throws {
        // What a version 2 peer does with a case it does not know (`decodeKnown`).
        let line = Data(#"{"sessionCatalogOfTheFuture":{"_0":{}}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: line) == nil)
    }

    @Test func theProtocolIsVersionThreeAndAnnouncesStructuredSessions() {
        #expect(ProtocolVersion.current == 3)
        #expect(HostFeature.structuredSessions.rawValue == "structuredSessions")
        // Announced: the host serves the structured sessions' messages, and confirms every input.
        #expect(HostFeature.current.isSuperset(of: [.structuredSessions, .confirmsInput]))
    }

    // MARK: Catalog

    static let catalog = SessionCatalog(
        sessionId: "s",
        commands: [
            AgentCommandInfo(
                name: "compact", summary: "Summarise the conversation", argumentHint: "[instructions]", aliases: ["c"],
                source: .octopod, route: .native(.compact), changesUserConfig: false),
            AgentCommandInfo(
                name: "model", summary: "Pick a model", argumentHint: nil, aliases: [], source: .builtin,
                route: .ui(.model), changesUserConfig: false),
            AgentCommandInfo(
                name: "deploy", summary: "", argumentHint: nil, aliases: [], source: .custom, route: .passthrough,
                changesUserConfig: true),
        ],
        agents: ["Explore"],
        models: [AgentModelOption(id: "opus", label: "Opus", efforts: ["low", "high"], defaultEffort: "high")],
        modes: [.rules, .acceptEdits, .plan],
        mcp: [McpServerInfo(name: "github", state: .needsAuth, toolCount: nil), McpServerInfo(name: "fs", state: .connected, toolCount: 4)])

    @Test func commandRoutesRoundTrip() throws {
        let info = AgentCommandInfo(name: "doctor", summary: "s", argumentHint: nil, aliases: [], source: .builtin,
                                    route: .terminal(reason: "interactive"), changesUserConfig: false)
        #expect(try roundTrip(info) == info)
        #expect(info.id == "doctor")
    }

    @Test func theCatalogRoundTrips() throws {
        #expect(try roundTrip(Self.catalog) == Self.catalog)
        #expect(Self.catalog.mcp.map(\.id) == ["github", "fs"])
    }

    @Test func unknownCatalogValuesAreNeutral() throws {
        #expect(try decode(AgentCommandInfo.Source.self, "\"plugin\"") == .unknown)
        #expect(try decode(AgentCommandInfo.Source.self, "\"skill\"") == .skill)
        #expect(try decode(AgentCommandInfo.Surface.self, "\"voice\"") == .unknown)
        #expect(try decode(AgentCommandInfo.Surface.self, "\"endSession\"") == .endSession)
        for surface: AgentCommandInfo.Surface in [.review, .mention, .background] {
            #expect(try decode(AgentCommandInfo.Surface.self, "\"\(surface.rawValue)\"") == surface)
        }
        #expect(try decode(McpServerInfo.State.self, "\"sleeping\"") == .unknown)
        #expect(try decode(McpServerInfo.State.self, "\"failed\"") == .failed)
        #expect(try decode(InputState.self, "\"teleported\"") == .queued)
        #expect(try decode(InputState.self, "\"dropped\"") == .dropped)
    }

    /// A newer host's command (a route or a native command this version cannot run) is left
    /// out; the rest of the catalog still arrives.
    @Test func aCommandThisVersionCannotReadIsLeftOutOfTheCatalog() throws {
        let known = try json(Self.catalog.commands[0])
        // `{"native":{"_0":"teleport"}}`: a native command this version cannot run.
        let future = known.replacingOccurrences(of: #""compact""#, with: #""teleport""#)
        #expect(try decode(AgentCommandInfo.self, future).route == .native(.unknown))
        let text = #"{"sessionId":"s","commands":[\#(future),\#(known),{"name":"x","route":{"hologram":{}}}],"#
            + #""agents":[],"models":[],"modes":["rules","warp","plan","plan"],"mcp":[]}"#
        let catalog = try decode(SessionCatalog.self, text)
        #expect(catalog.commands == [Self.catalog.commands[0]])
        #expect(catalog.modes == [.rules, .plan])
    }

    @Test func aModelOrServerThatDoesNotDecodeIsLeftOutOfTheCatalog() throws {
        let text = #"{"sessionId":"s","models":[{"id":7},{"id":"opus","label":"Opus","efforts":[],"defaultEffort":null}],"#
            + #""mcp":[{"name":"fs","state":"connected","toolCount":2},{"state":"connected"},"x"]}"#
        let catalog = try decode(SessionCatalog.self, text)
        #expect(catalog.models == [AgentModelOption(id: "opus", label: "Opus", efforts: [], defaultEffort: nil)])
        #expect(catalog.mcp == [McpServerInfo(name: "fs", state: .connected, toolCount: 2)])
    }

    @Test func aCatalogWithoutItsListsIsEmpty() throws {
        #expect(try decode(SessionCatalog.self, #"{"sessionId":"s"}"#) == SessionCatalog(
            sessionId: "s", commands: [], agents: [], models: [], modes: [], mcp: []))
        #expect(throws: DecodingError.self) { try decode(SessionCatalog.self, "{}") }
    }

    @Test(arguments: [Mention.Kind.file, .image, .agent, .skill, .app])
    func mentionsRoundTrip(_ kind: Mention.Kind) throws {
        let mention = Mention(kind: kind, name: "n", path: kind == .file ? "a/b.swift" : nil)
        #expect(try roundTrip(mention) == mention)
    }

    @Test func aMentionOfAnUnknownKindIsDroppedAndTheMessageKept() throws {
        #expect(try decode(Mention.Kind.self, "\"hologram\"") == .unknown)
        let line = #"{"sendText":{"sessionId":"s","text":"hi","mentions":[{"kind":"hologram","name":"x"},{"kind":"file","name":"a","path":"a"}]}}"#
        guard case .sendText("s", "hi", nil, let mentions?, nil) = try decode(ClientMessage.self, line) else {
            Issue.record("not a sendText"); return
        }
        #expect(mentions.count == 2)
        #expect(mentions.known == [Mention(kind: .file, name: "a", path: "a")])
    }

    // MARK: Forms

    @Test func everyFieldKindHasTheSynthesizedShape() throws {
        #expect(try json(FormField.Kind.text) == #"{"text":{}}"#)
        #expect(try json(FormField.Kind.choice(["a"])) == #"{"choice":{"_0":["a"]}}"#)
        for kind in [FormField.Kind.text, .number, .boolean, .choice(["a", "b"]), .unknown] {
            #expect(try roundTrip(kind) == kind)
        }
    }

    @Test(arguments: [#"{"date":{}}"#, #"{}"#, #"{"text":{},"number":{}}"#, #"{"choice":{}}"#, #"{"choice":{"_0":7}}"#])
    func aFieldKindThisVersionCannotReadIsUnknown(_ text: String) throws {
        #expect(try decode(FormField.Kind.self, text) == .unknown)
    }

    @Test func aFieldKindThatIsNotAnObjectIsRefused() {
        #expect(throws: DecodingError.self) { try decode(FormField.Kind.self, "7") }
    }

    /// A newer host's field kind does not cost the record its form: the fields this version
    /// reads stay, and the form cannot be accepted when a required field is unreadable.
    @Test func aFormKeepsItsReadableFields() throws {
        let fields = #"[{"key":"name","label":"Name","kind":{"text":{}},"required":true},"#
            + #"{"key":"when","label":"When","kind":{"date":{}},"required":REQUIRED}]"#
        let text = try json(Fixtures.pendingDecision).dropLast() + #","form":{"message":"m","fields":\#(fields)}}"#
        let optional = try decodeLine(DecisionRecord.self, text.replacingOccurrences(of: "REQUIRED", with: "false"))
        #expect(optional.form == FormPrompt(
            message: "m", fields: [
                FormField(key: "name", label: "Name", kind: .text, required: true),
                FormField(key: "when", label: "When", kind: .unknown, required: false),
            ], url: nil))
        #expect(optional.form?.canBeAccepted == true)
        let required = try decodeLine(DecisionRecord.self, text.replacingOccurrences(of: "REQUIRED", with: "true"))
        #expect(required.form?.fields.map(\.kind) == [.text, .unknown])
        #expect(required.form?.canBeAccepted == false)
    }

    // MARK: Commands

    @Test func aCommandNameThisVersionDoesNotKnowIsUnknown() throws {
        #expect(try decode(SessionCommand.Name.self, "\"teleport\"") == .unknown)
        #expect(try decode(SessionCommand.Name.self, "\"mcpList\"") == .mcpList)
        #expect(!SessionCommand.Name.allCases.contains(.unknown))
        #expect(SessionCommand.Name.allCases.count == 27)
        #expect(Set(SessionCommand.Name.allCases).count == 27)
        let line = #"{"commandOutput":{"sessionId":"s","command":"teleport","output":{"done":{}}}}"#
        #expect(try decode(ServerMessage.self, line) == .commandOutput(sessionId: "s", command: .unknown, output: .done))
    }

    @Test(arguments: [
        #"{"teleport":{"to":"mars"}}"#, #"{}"#, #"{"compact":{},"status":{}}"#, #"{"rewindFiles":{"itemId":7}}"#,
        #"{"unknown":{}}"#, #"{"review":{}}"#, #"{"mcpToggle":{"server":"x"}}"#,
    ])
    func aCommandThisVersionCannotReadIsUnknown(_ text: String) throws {
        let command = try decode(SessionCommand.self, text)
        #expect(command == .unknown)
        #expect(command.name == .unknown)
        #expect(command.isUnknown)
        #expect(try roundTrip(command) == .unknown)
    }

    @Test func aReviewTargetThisVersionCannotReadIsUnknown() throws {
        for text in [#"{"pullRequest":{"_0":"7"}}"#, #"{}"#, #"{"commit":{}}"#, #"{"commit":{"_0":"a"},"custom":{"_0":"b"}}"#] {
            #expect(try decode(ReviewTarget.self, text) == .unknown)
        }
        #expect(throws: DecodingError.self) { try decode(ReviewTarget.self, "7") }
        #expect(try roundTrip(ReviewTarget.unknown) == .unknown)
        let command = try decode(SessionCommand.self, #"{"review":{"_0":{"pullRequest":{"_0":"7"}}}}"#)
        #expect(command == .review(.unknown))
        #expect(command.isUnknown)
        #expect(!SessionCommand.review(.uncommitted).isUnknown)
        #expect(throws: DecodingError.self) { try decode(SessionCommand.self, "7") }
    }

    @Test func aWireKeyIsNeverANumber() {
        #expect(WireKey(intValue: 0) == nil)
        #expect(WireKey.value.intValue == nil)
        #expect(WireKey(stringValue: "a").stringValue == "a")
    }

    /// What keeps the link: a message this version knows, with a command it does not.
    @Test func aRunCommandWithANewerCommandStillDecodes() throws {
        let line = Data(#"{"runCommand":{"sessionId":"s","command":{"teleport":{}}}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: line) == .runCommand(sessionId: "s", command: .unknown))
    }

    @Test func everySessionCommandHasItsName() {
        #expect(SessionCommand.compact(instructions: nil).name == .compact)
        #expect(SessionCommand.rewindFiles(itemId: "u1", dryRun: true).name == .rewindFiles)
        #expect(Set(SessionCommand.allSamples.map(\.name)) == Set(SessionCommand.Name.allCases))
        #expect(SessionCommand.allSamples.count == SessionCommand.Name.allCases.count)
    }

    @Test(arguments: SessionCommand.allSamples)
    func everySessionCommandRoundTrips(_ command: SessionCommand) throws {
        #expect(try roundTrip(command) == command)
        #expect(try roundTrip(ClientMessage.runCommand(sessionId: "s", command: command)) == .runCommand(sessionId: "s", command: command))
    }

    @Test(arguments: [ReviewTarget.uncommitted, .baseBranch("main"), .commit("abc123"), .custom("only the tests")])
    func everyReviewTargetRoundTrips(_ target: ReviewTarget) throws {
        #expect(try roundTrip(SessionCommand.review(target)) == .review(target))
    }

    @Test(arguments: [
        CommandOutput.done, .text("42% used"), .table(title: "Hooks", rows: [["PreToolUse", "lint"]]),
        .mcp([McpServerInfo(name: "fs", state: .pending, toolCount: 0)]),
        .rewindPreview(files: ["a.swift"], added: 3, removed: 1), .openURL("https://example.com"),
        .forked(conversationId: "c2"), .unknown,
    ])
    func everyCommandOutputRoundTrips(_ output: CommandOutput) throws {
        #expect(try roundTrip(output) == output)
    }

    @Test func commandOutputHasTheSynthesizedShape() throws {
        #expect(try json(CommandOutput.done) == #"{"done":{}}"#)
        #expect(try json(CommandOutput.text("t")) == #"{"text":{"_0":"t"}}"#)
        #expect(try json(CommandOutput.forked(conversationId: "c")) == #"{"forked":{"conversationId":"c"}}"#)
    }

    @Test(arguments: [#"{"hologram":{"depth":3}}"#, #"{}"#, #"{"done":{},"text":{"_0":"x"}}"#])
    func anOutputThisVersionDoesNotKnowIsUnknown(_ text: String) throws {
        #expect(try decode(CommandOutput.self, text) == .unknown)
    }

    @Test(arguments: [#"[]"#, #"{"text":{}}"#, #"{"table":{"title":"t"}}"#])
    func aMalformedOutputIsRefused(_ text: String) {
        #expect(throws: DecodingError.self) { try decode(CommandOutput.self, text) }
    }
}
