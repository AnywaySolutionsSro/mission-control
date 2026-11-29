import Foundation
import MCProtocol

/// What a thread is loaded with (`thread/start`, `thread/resume`).
struct CodexThreadParams: Sendable, Equatable {
    let cwd: String
    let sandbox: CodexSandboxMode
    let approvalPolicy: CodexApprovalPolicy
    let model: String?
    let effort: String?
    /// The user's Codex hooks run, as in their terminal. Off only when the session asks.
    let hooksEnabled: Bool

    init(
        cwd: String, sandbox: CodexSandboxMode, approvalPolicy: CodexApprovalPolicy, model: String?, effort: String?,
        hooksEnabled: Bool = true
    ) {
        self.cwd = cwd
        self.sandbox = sandbox
        self.approvalPolicy = approvalPolicy
        self.model = model
        self.effort = effort
        self.hooksEnabled = hooksEnabled
    }
}

/// One turn, with the whole policy: Codex keeps the last turn's mode otherwise (spec §4.3).
struct CodexTurnParams: Sendable, Equatable {
    let threadId: String
    let input: [CodexInput]
    let mode: CodexCollaboration
    let approvalPolicy: CodexApprovalPolicy
    let sandbox: CodexSandboxPolicy
    /// The thread's model, from its `thread/start` or `thread/resume` result:
    /// `collaborationMode.settings` requires one.
    let model: String
    let effort: String?
    /// `clientUserMessageId`: the client's id for the message, which Codex echoes on the
    /// `userMessage` item, so the client's bubble is replaced in place.
    let clientId: String?
}

/// The only requests Octopod can send to app-server. A method that is not a case cannot be
/// sent: the config, plugin, account, memory and file writers and the unsandboxed runners of
/// spec §7.2 are deliberately missing, and no case can carry an amendment decision. The
/// session's writer takes requests only as `CodexMethod` (`JSONRPCMessage.request(id:_:)`).
enum CodexMethod: Sendable, Equatable {
    case initialize, threadStart(CodexThreadParams), threadResume(id: String, CodexThreadParams), threadFork(id: String, lastTurnId: String?)
    case threadRevert(id: String, beforeTurnId: String), threadNameSet(id: String, name: String), threadCompactStart(id: String)
    case threadTurnsList(id: String, cursor: String?), threadRead(id: String), turnStart(CodexTurnParams)
    case turnSteer(threadId: String, expectedTurnId: String, input: [CodexInput], clientId: String?)
    case turnInterrupt(threadId: String, turnId: String), reviewStart(threadId: String, ReviewTarget), modelList, collaborationModeList
    case skillsList(cwd: String), appList, pluginList, hooksList(cwd: String), mcpServerStatusList, mcpServerOauthLogin(name: String, threadId: String)
    case mcpServerReload, accountRead, accountRateLimitsRead, accountLoginStart, accountLoginCancel(loginId: String), configRead(cwd: String)
    case fuzzyFileSearch(query: String, roots: [String]), queueAdd(threadId: String, clientId: String, input: [CodexInput])
    case queueList(threadId: String), queueDelete(threadId: String, id: String)
    case backgroundTerminalsList(threadId: String), backgroundTerminalsTerminate(threadId: String, id: String), backgroundTerminalsClean(threadId: String)
    case goalSet(threadId: String, String), goalGet(threadId: String), goalClear(threadId: String), memoryModeSet(threadId: String, Bool), memoryStatus

    /// `clientInfo.version` in the handshake. Informational: Codex puts its own version in `userAgent`.
    static let clientVersion = "1.0.0"

    var name: String {
        switch self {
        case .initialize: "initialize"
        case .threadStart: "thread/start"
        case .threadResume: "thread/resume"
        case .threadFork: "thread/fork"
        case .threadRevert: "thread/revert"
        case .threadNameSet: "thread/name/set"
        case .threadCompactStart: "thread/compact/start"
        case .threadTurnsList: "thread/turns/list"
        case .threadRead: "thread/read"
        case .turnStart: "turn/start"
        case .turnSteer: "turn/steer"
        case .turnInterrupt: "turn/interrupt"
        case .reviewStart: "review/start"
        case .modelList: "model/list"
        case .collaborationModeList: "collaborationMode/list"
        case .skillsList: "skills/list"
        case .appList: "app/list"
        case .pluginList: "plugin/list"
        case .hooksList: "hooks/list"
        case .mcpServerStatusList: "mcpServerStatus/list"
        case .mcpServerOauthLogin: "mcpServer/oauth/login"
        case .mcpServerReload: "config/mcpServer/reload"
        case .accountRead: "account/read"
        case .accountRateLimitsRead: "account/rateLimits/read"
        case .accountLoginStart: "account/login/start"
        case .accountLoginCancel: "account/login/cancel"
        case .configRead: "config/read"
        case .fuzzyFileSearch: "fuzzyFileSearch"
        case .queueAdd: "thread/queue/add"
        case .queueList: "thread/queue/list"
        case .queueDelete: "thread/queue/delete"
        case .backgroundTerminalsList: "thread/backgroundTerminals/list"
        case .backgroundTerminalsTerminate: "thread/backgroundTerminals/terminate"
        case .backgroundTerminalsClean: "thread/backgroundTerminals/clean"
        case .goalSet: "thread/goal/set"
        case .goalGet: "thread/goal/get"
        case .goalClear: "thread/goal/clear"
        case .memoryModeSet: "thread/memoryMode/set"
        case .memoryStatus: "memory/status"
        }
    }

    /// One sample of every case, in declaration order, for the tests that scan what can be sent.
    static let allSamples: [CodexMethod] = {
        let thread = CodexThreadParams(cwd: "/ws", sandbox: .workspaceWrite, approvalPolicy: .onRequest, model: "m", effort: "e")
        let turn = CodexTurnParams(
            threadId: "t", input: [.text("x")], mode: .plan, approvalPolicy: .never, sandbox: .workspaceWrite(network: false),
            model: "m", effort: "e", clientId: "c")
        return [
            .initialize, .threadStart(thread), .threadResume(id: "t", thread), .threadFork(id: "t", lastTurnId: "u"),
            .threadRevert(id: "t", beforeTurnId: "u"), .threadNameSet(id: "t", name: "n"), .threadCompactStart(id: "t"),
            .threadTurnsList(id: "t", cursor: "c"), .threadRead(id: "t"), .turnStart(turn),
            .turnSteer(threadId: "t", expectedTurnId: "u", input: [.text("x")], clientId: "c"),
            .turnInterrupt(threadId: "t", turnId: "u"),
            .reviewStart(threadId: "t", .uncommitted), .modelList, .collaborationModeList, .skillsList(cwd: "/ws"), .appList,
            .pluginList, .hooksList(cwd: "/ws"), .mcpServerStatusList, .mcpServerOauthLogin(name: "s", threadId: "t"),
            .mcpServerReload, .accountRead, .accountRateLimitsRead, .accountLoginStart, .accountLoginCancel(loginId: "l"),
            .configRead(cwd: "/ws"), .fuzzyFileSearch(query: "q", roots: ["/ws"]),
            .queueAdd(threadId: "t", clientId: "c", input: [.text("x")]), .queueList(threadId: "t"),
            .queueDelete(threadId: "t", id: "q"), .backgroundTerminalsList(threadId: "t"),
            .backgroundTerminalsTerminate(threadId: "t", id: "p"), .backgroundTerminalsClean(threadId: "t"),
            .goalSet(threadId: "t", "g"), .goalGet(threadId: "t"), .goalClear(threadId: "t"),
            .memoryModeSet(threadId: "t", true), .memoryStatus,
        ]
    }()
}

// MARK: Params

extension CodexMethod {
    /// The request's `params`; `.null` for the methods that take none.
    func params() -> JSONValue {
        switch self {
        case .initialize: Self.handshake
        case .threadStart(let thread): Self.load(thread, extra: [:])
        case .threadResume(let id, let thread): Self.load(thread, extra: ["threadId": .string(id), "excludeTurns": .bool(true)])
        case .threadFork(let id, let lastTurnId): Self.fork(id, lastTurnId: lastTurnId)
        case .threadRevert(let id, let before): obj(["threadId": .string(id), "beforeTurnId": .string(before)])
        case .threadNameSet(let id, let name): obj(["threadId": .string(id), "name": .string(name)])
        case .threadCompactStart(let id), .queueList(let id), .backgroundTerminalsList(let id), .backgroundTerminalsClean(let id),
             .goalGet(let id), .goalClear(let id):
            obj(["threadId": .string(id)])
        case .threadTurnsList(let id, let cursor):
            obj(["threadId": .string(id), "cursor": cursor.map(JSONValue.string), "sortDirection": .string("asc"), "itemsView": .string("full")])
        case .threadRead(let id): obj(["threadId": .string(id), "includeTurns": .bool(false)])
        case .turnStart(let turn): Self.turn(turn)
        case .turnSteer(let thread, let expected, let input, let clientId):
            obj(["threadId": .string(thread), "expectedTurnId": .string(expected), "input": .array(input.map(\.json)),
                 "clientUserMessageId": clientId.map(JSONValue.string)])
        case .turnInterrupt(let thread, let turn): obj(["threadId": .string(thread), "turnId": .string(turn)])
        case .reviewStart(let thread, let target): obj(["threadId": .string(thread), "target": Self.review(target), "delivery": .string("inline")])
        case .modelList, .collaborationModeList, .appList, .pluginList, .mcpServerStatusList, .memoryStatus: obj([:])
        case .skillsList(let cwd), .hooksList(let cwd): obj(["cwds": .array([.string(cwd)])])
        case .mcpServerOauthLogin(let name, let thread): obj(["name": .string(name), "threadId": .string(thread)])
        case .mcpServerReload, .accountRateLimitsRead: .null
        case .accountRead: obj(["refreshToken": .bool(false)])
        // Always the subscription: the API-key login is not offered (spec §7.1).
        case .accountLoginStart: obj(["type": .string("chatgpt")])
        case .accountLoginCancel(let id): obj(["loginId": .string(id)])
        // With its layers: folder trust counts only from the user's own layer (`CodexTrust`).
        case .configRead(let cwd): obj(["cwd": .string(cwd), "includeLayers": .bool(true)])
        case .fuzzyFileSearch(let query, let roots): obj(["query": .string(query), "roots": .array(roots.map(JSONValue.string))])
        case .queueAdd(let thread, let clientId, let input):
            obj(["threadId": .string(thread), "clientUserMessageId": .string(clientId), "input": .array(input.map(\.json))])
        case .queueDelete(let thread, let id): obj(["threadId": .string(thread), "queuedSubmissionId": .string(id)])
        case .backgroundTerminalsTerminate(let thread, let id): obj(["threadId": .string(thread), "processId": .string(id)])
        case .goalSet(let thread, let objective): obj(["threadId": .string(thread), "objective": .string(objective)])
        case .memoryModeSet(let thread, let on): obj(["threadId": .string(thread), "mode": .string(on ? "enabled" : "disabled")])
        }
    }

    private static let handshake = obj([
        "clientInfo": obj(["name": .string("octopod"), "title": .string("Octopod"), "version": .string(clientVersion)]),
        "capabilities": obj(["experimentalApi": .bool(true)]),
    ])

    /// `thread/start` and `thread/resume` send the same policy and `config` every time: Codex
    /// keeps neither across a load (spec §4.3). `extra` adds the request's own members and
    /// never shadows the policy: the policy is written last, and the keys must not overlap.
    private static func load(_ thread: CodexThreadParams, extra: [String: JSONValue?]) -> JSONValue {
        let policy: [String: JSONValue?] = [
            "cwd": .string(thread.cwd), "sandbox": thread.sandbox.json, "approvalPolicy": thread.approvalPolicy.json,
            "model": thread.model.map(JSONValue.string),
            "config": CodexLaunch.config(effort: thread.effort, hooksEnabled: thread.hooksEnabled),
        ]
        precondition(Set(extra.keys).isDisjoint(with: policy.keys))
        var members = extra
        for (key, value) in policy { members[key] = value }
        return obj(members)
    }

    /// Loaded read-only: the forked session resumes it with its own policy, and a writable load
    /// could record folder trust (spec §7.3).
    private static func fork(_ id: String, lastTurnId: String?) -> JSONValue {
        obj([
            "threadId": .string(id), "lastTurnId": lastTurnId.map(JSONValue.string), "excludeTurns": .bool(true),
            "sandbox": CodexSandboxMode.readOnly.json, "approvalPolicy": CodexApprovalPolicy.onRequest.json,
        ])
    }

    private static func turn(_ turn: CodexTurnParams) -> JSONValue {
        let settings = obj(["model": .string(turn.model), "reasoning_effort": turn.effort.map(JSONValue.string)])
        return obj([
            "threadId": .string(turn.threadId), "input": .array(turn.input.map(\.json)),
            "collaborationMode": obj(["mode": .string(turn.mode.mode), "settings": settings]),
            "approvalPolicy": turn.approvalPolicy.json, "sandboxPolicy": turn.sandbox.json,
            "model": .string(turn.model), "effort": turn.effort.map(JSONValue.string),
            "clientUserMessageId": turn.clientId.map(JSONValue.string),
        ])
    }

    /// Nil for a target this version cannot read: the request then has no target and Codex
    /// refuses it, rather than reviewing something the user did not pick.
    private static func review(_ target: ReviewTarget) -> JSONValue? {
        switch target {
        case .uncommitted: obj(["type": .string("uncommittedChanges")])
        case .baseBranch(let branch): obj(["type": .string("baseBranch"), "branch": .string(branch)])
        case .commit(let sha): obj(["type": .string("commit"), "sha": .string(sha)])
        case .custom(let text): obj(["type": .string("custom"), "instructions": .string(text)])
        case .unknown: nil
        }
    }
}

/// An object without its nil members.
private func obj(_ members: [String: JSONValue?]) -> JSONValue {
    .object(members.compactMapValues { $0 })
}
