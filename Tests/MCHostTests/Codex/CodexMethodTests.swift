import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: `CodexMethod` is the only way to build a request, so what it cannot express cannot be
/// sent (spec §7.2). Every turn and every thread load carries the whole policy (spec §4.3).
struct CodexMethodTests {
    static let trusted = CodexLaunch.policy(mode: .rules, folderTrusted: true)
    static let thread = CodexThreadParams(
        cwd: "/ws", sandbox: .workspaceWrite, approvalPolicy: .onRequest, model: "gpt-6.2-astra", effort: "low")
    static let turn = CodexTurnParams(
        threadId: "thr-1", input: [.text("hi")], mode: trusted.collaboration, approvalPolicy: trusted.approval,
        sandbox: trusted.sandbox, model: "gpt-6.2-astra", effort: "low", clientId: nil)

    @Test func everyTurnCarriesModeApprovalAndSandbox() {
        let params = CodexMethod.turnStart(Self.turn).params()
        #expect(params["collaborationMode"]?["mode"] == "default")
        #expect(params["approvalPolicy"] == "on-request"); #expect(params["sandboxPolicy"]?["type"] == "workspaceWrite")
        #expect(params == [
            "threadId": "thr-1", "input": [["type": "text", "text": "hi", "text_elements": []]],
            "collaborationMode": ["mode": "default", "settings": ["model": "gpt-6.2-astra", "reasoning_effort": "low"]],
            "approvalPolicy": "on-request", "sandboxPolicy": ["type": "workspaceWrite", "networkAccess": false],
            "model": "gpt-6.2-astra", "effort": "low",
        ])
    }

    /// The model is always sent (`collaborationMode.settings` requires it); an effort only when chosen.
    @Test func aTurnWithoutAnEffortStillNamesItsModel() {
        let plan = CodexLaunch.policy(mode: .plan, folderTrusted: true)
        let turn = CodexTurnParams(
            threadId: "t", input: [], mode: plan.collaboration, approvalPolicy: plan.approval, sandbox: plan.sandbox,
            model: "gpt-6.2-astra", effort: nil, clientId: nil)
        #expect(CodexMethod.turnStart(turn).params() == [
            "threadId": "t", "input": [], "collaborationMode": ["mode": "plan", "settings": ["model": "gpt-6.2-astra"]],
            "approvalPolicy": "on-request", "sandboxPolicy": ["type": "readOnly", "networkAccess": false],
            "model": "gpt-6.2-astra",
        ])
    }

    /// The id the client gave a message goes out with it and comes back on its `userMessage` item.
    @Test func theClientsIdRoundTrips() throws {
        let turn = CodexTurnParams(
            threadId: "t", input: [.text("hi")], mode: .standard, approvalPolicy: .onRequest, sandbox: .readOnly(network: false),
            model: "m", effort: nil, clientId: "C-1")
        let sent = [CodexMethod.turnStart(turn).params(),
                    CodexMethod.turnSteer(threadId: "t", expectedTurnId: "u", input: [.text("hi")], clientId: "C-1").params()]
        for params in sent {
            let id = try #require(params["clientUserMessageId"]?.stringValue)
            let echoed: JSONValue = ["type": "userMessage", "id": "u1", "clientId": .string(id), "content": params["input"] ?? []]
            #expect(CodexThreadItem.decode(echoed) == .userMessage(CodexUserMessage(id: "u1", content: [.text("hi")], clientId: "C-1")))
        }
        #expect(CodexMethod.turnSteer(threadId: "t", expectedTurnId: "u", input: [], clientId: nil).params()["clientUserMessageId"] == nil)
    }

    @Test func startAndResumeBothCarryTheConfig() {
        for method in [CodexMethod.threadStart(Self.thread), .threadResume(id: "t", Self.thread)] {
            #expect(method.params()["config"] == ["model_reasoning_effort": "low"])
        }
        let hooksOff = CodexThreadParams(
            cwd: "/ws", sandbox: .workspaceWrite, approvalPolicy: .onRequest, model: nil, effort: nil, hooksEnabled: false)
        for method in [CodexMethod.threadStart(hooksOff), .threadResume(id: "t", hooksOff)] {
            #expect(method.params()["config"]?["features.hooks"] == false)
        }
        #expect(CodexMethod.threadResume(id: "t", Self.thread).params()["excludeTurns"] == true)
        #expect(CodexMethod.threadStart(Self.thread).params() == [
            "cwd": "/ws", "sandbox": "workspace-write", "approvalPolicy": "on-request", "model": "gpt-6.2-astra",
            "config": ["model_reasoning_effort": "low"],
        ])
        let bare = CodexThreadParams(cwd: "/ws", sandbox: .readOnly, approvalPolicy: .never, model: nil, effort: nil)
        #expect(CodexMethod.threadResume(id: "thr-1", bare).params() == [
            "threadId": "thr-1", "excludeTurns": true, "cwd": "/ws", "sandbox": "read-only", "approvalPolicy": "never",
            "config": [:],
        ])
    }

    /// A load's own members (`threadId`, `excludeTurns`) sit beside the policy, never over it.
    @Test func aResumeKeepsItsIdBesideThePolicy() {
        let params = CodexMethod.threadResume(id: "thr-9", Self.thread).params()
        #expect(params["threadId"] == "thr-9"); #expect(params["cwd"] == "/ws"); #expect(params["sandbox"] == "workspace-write")
    }

    @Test func aForkIsLoadedReadOnly() {
        #expect(CodexMethod.threadFork(id: "t", lastTurnId: "u").params() == [
            "threadId": "t", "lastTurnId": "u", "excludeTurns": true, "sandbox": "read-only", "approvalPolicy": "on-request",
        ])
        #expect(CodexMethod.threadFork(id: "t", lastTurnId: nil).params()["lastTurnId"] == nil)
    }

    @Test func noSendableMethodIsBanned() {
        let banned = ["config/value/write", "config/batchWrite", "thread/shellCommand", "command/exec", "process/spawn", "fs/writeFile",
                      "fs/remove", "plugin/install", "plugin/uninstall", "skills/config/write", "account/logout", "memory/reset"]
        #expect(Set(CodexMethod.allSamples.map(\.name)).isDisjoint(with: banned))
        #expect(!CodexMethod.allSamples.contains { String(describing: $0.params()).contains("Amendment") })
    }

    /// Exhaustive: a new case fails to compile here until it has a sample in `allSamples`.
    static func sampleIndex(_ method: CodexMethod) -> Int {
        switch method {
        case .initialize: 0
        case .threadStart: 1
        case .threadResume: 2
        case .threadFork: 3
        case .threadRevert: 4
        case .threadNameSet: 5
        case .threadCompactStart: 6
        case .threadTurnsList: 7
        case .threadRead: 8
        case .turnStart: 9
        case .turnSteer: 10
        case .turnInterrupt: 11
        case .reviewStart: 12
        case .modelList: 13
        case .collaborationModeList: 14
        case .skillsList: 15
        case .appList: 16
        case .pluginList: 17
        case .hooksList: 18
        case .mcpServerStatusList: 19
        case .mcpServerOauthLogin: 20
        case .mcpServerReload: 21
        case .accountRead: 22
        case .accountRateLimitsRead: 23
        case .accountLoginStart: 24
        case .accountLoginCancel: 25
        case .configRead: 26
        case .fuzzyFileSearch: 27
        case .queueAdd: 28
        case .queueList: 29
        case .queueDelete: 30
        case .backgroundTerminalsList: 31
        case .backgroundTerminalsTerminate: 32
        case .backgroundTerminalsClean: 33
        case .goalSet: 34
        case .goalGet: 35
        case .goalClear: 36
        case .memoryModeSet: 37
        case .memoryStatus: 38
        }
    }

    @Test func everyCaseHasExactlyOneSample() {
        #expect(CodexMethod.allSamples.map(Self.sampleIndex) == Array(0..<39))
    }

    @Test func noMethodNameIsOutsideTheReviewedList() {
        let names = CodexMethod.allSamples.map(\.name)
        #expect(names == Self.reviewedNames)
        #expect(Set(names).count == names.count)
        let writers = ["write", "install", "logout", "reset", "exec", "spawn", "remove", "copy", "createDirectory",
                       "shellCommand", "enablement", "marketplace", "modelProvider", "danger", "apiKey"]
        for name in names { #expect(!writers.contains { name.contains($0) }, "\(name)") }
        for params in CodexMethod.allSamples.map({ String(describing: $0.params()) }) {
            #expect(!params.contains("danger")); #expect(!params.contains("apiKey"))
        }
    }

    static let reviewedNames = [
        "initialize", "thread/start", "thread/resume", "thread/fork", "thread/revert", "thread/name/set",
        "thread/compact/start", "thread/turns/list", "thread/read", "turn/start", "turn/steer", "turn/interrupt",
        "review/start", "model/list", "collaborationMode/list", "skills/list", "app/list", "plugin/list",
        "hooks/list", "mcpServerStatus/list", "mcpServer/oauth/login", "config/mcpServer/reload", "account/read",
        "account/rateLimits/read", "account/login/start", "account/login/cancel", "config/read", "fuzzyFileSearch",
        "thread/queue/add", "thread/queue/list", "thread/queue/delete", "thread/backgroundTerminals/list",
        "thread/backgroundTerminals/terminate", "thread/backgroundTerminals/clean", "thread/goal/set",
        "thread/goal/get", "thread/goal/clear", "thread/memoryMode/set", "memory/status",
    ]

    @Test func theHandshakeAsksForTheExperimentalApi() {
        #expect(CodexMethod.initialize.params() == [
            "clientInfo": ["name": "octopod", "title": "Octopod", "version": .string(CodexMethod.clientVersion)],
            "capabilities": ["experimentalApi": true],
        ])
    }

    @Test func signInIsAlwaysTheSubscription() {
        #expect(CodexMethod.accountLoginStart.params() == ["type": "chatgpt"])
        #expect(CodexMethod.accountRead.params() == ["refreshToken": false])
        #expect(CodexMethod.accountLoginCancel(loginId: "l").params() == ["loginId": "l"])
    }

    @Test func historyIsReadOldestFirstWithEveryItem() {
        #expect(CodexMethod.threadTurnsList(id: "t", cursor: nil).params()
            == ["threadId": "t", "sortDirection": "asc", "itemsView": "full"])
        #expect(CodexMethod.threadTurnsList(id: "t", cursor: "c").params()["cursor"] == "c")
        #expect(CodexMethod.threadRead(id: "t").params() == ["threadId": "t", "includeTurns": false])
    }

    @Test func inputsEncodeEveryKind() {
        let input: [CodexInput] = [.text("a"), .localImage(path: "/i.png"), .skill(name: "s", path: "/s"), .mention(name: "m", path: "/m")]
        #expect(CodexMethod.turnSteer(threadId: "t", expectedTurnId: "u", input: input, clientId: nil).params() == [
            "threadId": "t", "expectedTurnId": "u",
            "input": [
                ["type": "text", "text": "a", "text_elements": []], ["type": "localImage", "path": "/i.png"],
                ["type": "skill", "name": "s", "path": "/s"], ["type": "mention", "name": "m", "path": "/m"],
            ],
        ])
        #expect(CodexMethod.queueAdd(threadId: "t", clientId: "C", input: [.text("b")]).params() == [
            "threadId": "t", "clientUserMessageId": "C", "input": [["type": "text", "text": "b", "text_elements": []]],
        ])
    }

    @Test func reviewTargetsMapToTheirWireShapes() {
        let targets: [(ReviewTarget, JSONValue)] = [
            (.uncommitted, ["type": "uncommittedChanges"]), (.baseBranch("main"), ["type": "baseBranch", "branch": "main"]),
            (.commit("abc"), ["type": "commit", "sha": "abc"]), (.custom("look"), ["type": "custom", "instructions": "look"]),
        ]
        for (target, wire) in targets {
            #expect(CodexMethod.reviewStart(threadId: "t", target).params() == ["threadId": "t", "target": wire, "delivery": "inline"])
        }
    }

    @Test func anUnreadableReviewTargetIsNeverGuessed() {
        #expect(CodexMethod.reviewStart(threadId: "t", .unknown).params() == ["threadId": "t", "delivery": "inline"])
    }

    @Test func theSmallMethodsCarryTheirArguments() {
        let cases: [(CodexMethod, JSONValue)] = [
            (.threadRevert(id: "t", beforeTurnId: "u"), ["threadId": "t", "beforeTurnId": "u"]),
            (.threadNameSet(id: "t", name: "n"), ["threadId": "t", "name": "n"]),
            (.threadCompactStart(id: "t"), ["threadId": "t"]),
            (.modelList, [:]), (.collaborationModeList, [:]), (.appList, [:]), (.pluginList, [:]),
            (.skillsList(cwd: "/ws"), ["cwds": ["/ws"]]), (.hooksList(cwd: "/ws"), ["cwds": ["/ws"]]),
            (.mcpServerStatusList, [:]), (.mcpServerOauthLogin(name: "zoo", threadId: "t"), ["name": "zoo", "threadId": "t"]),
            (.mcpServerReload, .null), (.accountRateLimitsRead, .null),
            (.configRead(cwd: "/ws"), ["cwd": "/ws", "includeLayers": false]),
            (.fuzzyFileSearch(query: "q", roots: ["/ws"]), ["query": "q", "roots": ["/ws"]]),
            (.queueList(threadId: "t"), ["threadId": "t"]),
            (.queueDelete(threadId: "t", id: "q1"), ["threadId": "t", "queuedSubmissionId": "q1"]),
            (.backgroundTerminalsList(threadId: "t"), ["threadId": "t"]),
            (.backgroundTerminalsTerminate(threadId: "t", id: "p1"), ["threadId": "t", "processId": "p1"]),
            (.backgroundTerminalsClean(threadId: "t"), ["threadId": "t"]),
            (.goalSet(threadId: "t", "ship"), ["threadId": "t", "objective": "ship"]),
            (.goalGet(threadId: "t"), ["threadId": "t"]), (.goalClear(threadId: "t"), ["threadId": "t"]),
            (.memoryModeSet(threadId: "t", true), ["threadId": "t", "mode": "enabled"]),
            (.memoryModeSet(threadId: "t", false), ["threadId": "t", "mode": "disabled"]),
            (.memoryStatus, [:]),
        ]
        for (method, params) in cases { #expect(method.params() == params, "\(method.name)") }
    }
}
