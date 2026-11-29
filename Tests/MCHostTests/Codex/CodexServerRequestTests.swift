import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: what app-server asks of Octopod. Only five requests are understood; everything else,
/// and anything malformed, is `unsupported`, which is answered with an error, never an allow.
struct CodexServerRequestTests {
    static func requests() throws -> [(JSONRPCID, CodexServerRequest)] {
        try CodexFixture.messages("lines-approvals").compactMap { message in
            guard case .request(let id, let method, let params) = message else { return nil }
            return (id, CodexServerRequest.decode(method: method, params: params))
        }
    }

    @Test func recordedRequestsDecode() throws {
        let requests = try Self.requests()
        #expect(requests.map(\.0) == (0...10).map { JSONRPCID.number(Int64($0)) } + [.string("s-11")])
        #expect(requests.map(\.1) == [
            .commandApproval(CodexCommandApproval(
                threadId: "thr-1", turnId: "turn-1", itemId: "exec-2", approvalId: nil, command: "/bin/zsh -lc 'touch b.txt'",
                cwd: "/ws", reason: "Allow touch b.txt to write in the workspace?",
                availableDecisions: [.accept, .acceptForSession, .decline, .cancel])),
            .fileChangeApproval(CodexFileChangeApproval(threadId: "thr-1", turnId: "turn-1", itemId: "patch-1", reason: nil, grantRoot: nil)),
            .elicitation(CodexElicitation(
                threadId: "thr-1", turnId: "turn-1", serverName: "node_repl", mode: "form",
                message: "Allow the node_repl MCP server to run tool \"js\"?", requestedSchema: ["type": "object", "properties": [:]],
                url: nil, elicitationId: nil,
                meta: ["codex_approval_kind": "mcp_tool_call", "tool_name": "js", "tool_params": ["code": "nodeRepl.write(6*7)"]])),
            .elicitation(CodexElicitation(
                threadId: "thr-1", turnId: nil, serverName: "zoo", mode: "form", message: "Which animal?",
                requestedSchema: ["type": "object", "properties": ["animal": ["type": "string"]], "required": ["animal"]],
                url: nil, elicitationId: nil, meta: nil)),
            .userInput(CodexUserInputRequest(threadId: "thr-1", turnId: "turn-1", itemId: "ask-1", questions: [
                CodexQuestion(id: "indentation", header: "Indentation", question: "Tabs or spaces?", isOther: true, isSecret: false,
                              options: [CodexQuestionOption(label: "Spaces (Recommended)", description: "Four spaces"),
                                        CodexQuestionOption(label: "Tabs", description: "One tab")]),
                CodexQuestion(id: "token", header: "Token", question: "Paste the token", isOther: false, isSecret: true, options: []),
            ])),
            .permissionsApproval(CodexPermissionsApproval(
                threadId: "thr-1", turnId: "turn-1", itemId: "perm-1", cwd: "/ws", reason: "Needs network",
                permissions: ["network": ["enabled": true]])),
            .unsupported(method: "item/tool/call"), .unsupported(method: "execCommandApproval"),
            .unsupported(method: "applyPatchApproval"), .unsupported(method: "account/chatgptAuthTokens/refresh"),
            .unsupported(method: "attestation/generate"), .unsupported(method: "item/commandExecution/requestApproval"),
        ])
    }

    @Test func anAmendmentIsNeverOfferedOnward() throws {
        let approval = try Self.requests()[0].1
        #expect(!String(describing: approval).contains("Amendment"))
        #expect(!String(describing: approval).contains("execpolicy"))
    }

    @Test func noDecisionCanPersistARule() {
        #expect(CodexApprovalDecision.allCases.map(\.result) == [
            ["decision": "accept"], ["decision": "acceptForSession"], ["decision": "decline"], ["decision": "cancel"],
        ])
    }

    @Test func malformedApprovalsAreUnsupported() {
        let base: [String: JSONValue] = ["threadId": "t", "turnId": "u", "itemId": "i", "startedAtMs": 1]
        let cases: [(String, JSONValue)] = [
            ("item/commandExecution/requestApproval", .object(base.filter { $0.key != "itemId" })),
            ("item/fileChange/requestApproval", .object(base.filter { $0.key != "turnId" })),
            ("item/permissions/requestApproval", .object(base)),
            ("item/tool/requestUserInput", .object(base.merging(["questions": "x"]) { $1 })),
            ("mcpServer/elicitation/request", ["threadId": "t", "mode": "form", "message": "m"]),
            ("mcpServer/elicitation/request", ["threadId": "t", "serverName": "s", "message": "m"]),
            ("mcpServer/elicitation/request", ["threadId": "t", "serverName": "s", "mode": "form"]),
            ("item/fileChange/requestApproval", "not an object"),
        ]
        for (method, params) in cases {
            #expect(CodexServerRequest.decode(method: method, params: params) == .unsupported(method: method), "\(method)")
        }
    }

    @Test func aMalformedQuestionIsLeftOutAndNoQuestionsIsUnsupported() {
        let params: JSONValue = ["threadId": "t", "turnId": "u", "itemId": "i", "questions": [
            ["id": "a", "header": "A", "question": "?", "options": [["label": "x"], ["label": "y", "description": "z"]]],
            ["id": "b", "question": "?"], "loose",
        ]]
        #expect(CodexServerRequest.decode(method: "item/tool/requestUserInput", params: params) == .userInput(CodexUserInputRequest(
            threadId: "t", turnId: "u", itemId: "i",
            questions: [CodexQuestion(id: "a", header: "A", question: "?", isOther: false, isSecret: false,
                                      options: [CodexQuestionOption(label: "y", description: "z")])])))
        let none: JSONValue = ["threadId": "t", "turnId": "u", "itemId": "i", "questions": [["id": "b"]]]
        #expect(CodexServerRequest.decode(method: "item/tool/requestUserInput", params: none)
            == .unsupported(method: "item/tool/requestUserInput"))
    }

    @Test func aUrlElicitationKeepsItsUrlAndAVerificationReadsItsDescription() {
        let url: JSONValue = ["threadId": "t", "serverName": "s", "mode": "url", "message": "Sign in",
                              "url": "https://example.com", "elicitationId": "e1"]
        #expect(CodexServerRequest.decode(method: "mcpServer/elicitation/request", params: url) == .elicitation(CodexElicitation(
            threadId: "t", turnId: nil, serverName: "s", mode: "url", message: "Sign in", requestedSchema: nil,
            url: "https://example.com", elicitationId: "e1", meta: nil)))
        let verify: JSONValue = ["threadId": "t", "serverName": "s", "mode": "openai/userVerification",
                                 "title": "T", "description": "Confirm it is you", "challenge": "c"]
        #expect(CodexServerRequest.decode(method: "mcpServer/elicitation/request", params: verify) == .elicitation(CodexElicitation(
            threadId: "t", turnId: nil, serverName: "s", mode: "openai/userVerification", message: "Confirm it is you",
            requestedSchema: nil, url: nil, elicitationId: nil, meta: nil)))
    }

    @Test func aCommandApprovalWithoutDecisionsLeavesThemOpen() {
        let params: JSONValue = ["threadId": "t", "turnId": "u", "itemId": "i", "approvalId": "a",
                                 "availableDecisions": .null]
        #expect(CodexServerRequest.decode(method: "item/commandExecution/requestApproval", params: params) == .commandApproval(
            CodexCommandApproval(threadId: "t", turnId: "u", itemId: "i", approvalId: "a", command: nil, cwd: nil, reason: nil,
                                 availableDecisions: nil)))
    }
}
