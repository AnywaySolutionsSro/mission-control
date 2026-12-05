import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// An image a message names by its absolute path is admitted only from the session's own
/// uploads folder (`AgentLaunchSpec.uploadFolder`); any other absolute path is refused.
@Suite struct CodexUploadAdmitTests {
    typealias H = CodexHarness

    private func session(uploads: URL?) -> CodexSession {
        let base = H.spec()
        let spec = AgentLaunchSpec(
            sessionId: base.sessionId, agent: .codex, executable: base.executable, workingDirectory: base.workingDirectory,
            conversation: base.conversation, mode: base.mode, model: nil, effort: nil, extraDirectories: [], folderTrusted: true,
            environment: base.environment, uploadFolder: uploads)
        return CodexSession(
            spec: spec, transport: CodexRefusingTransport(AgentScript(steps: [])), clock: { Date(timeIntervalSince1970: 0) },
            log: { _ in })
    }

    @Test func anImageIsTakenByItsAbsolutePathOnlyFromTheUploadsFolder() async throws {
        let uploads = URL(fileURLWithPath: "/tmp/octopod-scripted/uploads")
        let codex = session(uploads: uploads)
        let upload = Mention(kind: .image, name: "shot", path: uploads.path + "/shot.png")
        try await codex.admit(codexInput("look", mentions: [upload]))
        let elsewhere = Mention(kind: .image, name: "shot", path: "/tmp/elsewhere/shot.png")
        await #expect(throws: AgentFailure.refused(CodexAttachments.Refusal.path.rawValue)) {
            try await codex.admit(codexInput("look", mentions: [elsewhere]))
        }
        // A file is never taken by an absolute path, even from the uploads folder.
        let file = Mention(kind: .file, name: "shot", path: uploads.path + "/shot.png")
        await #expect(throws: AgentFailure.refused(CodexAttachments.Refusal.path.rawValue)) {
            try await codex.admit(codexInput("look", mentions: [file]))
        }
        // Without an uploads folder no absolute path is.
        await #expect(throws: AgentFailure.refused(CodexAttachments.Refusal.path.rawValue)) {
            try await session(uploads: nil).admit(codexInput("look", mentions: [upload]))
        }
    }
}
