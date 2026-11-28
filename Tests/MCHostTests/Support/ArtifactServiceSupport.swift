import Foundation
import MCProtocol
@testable import MCHost

/// The project-only calls the artifact tests were written against (before A2 added roots).
extension ArtifactService {
    func list(sessionId: String, projectPath: String) async -> [ServerMessage] {
        await list(sessionId: sessionId, roots: ArtifactRoots(project: projectPath))
    }

    func pin(sessionId: String, projectPath: String, relativePath: String) async -> [ServerMessage] {
        await pin(sessionId: sessionId, roots: ArtifactRoots(project: projectPath), relativePath: relativePath)
    }

    func unpin(sessionId: String, projectPath: String, relativePath: String) async -> [ServerMessage] {
        await unpin(sessionId: sessionId, roots: ArtifactRoots(project: projectPath), relativePath: relativePath)
    }

    func readChunk(
        client: UUID, sessionId: String, projectPath: String, artifactId: String, offset: Int64, length: Int
    ) async -> [ServerMessage] {
        await readChunk(
            client: client, sessionId: sessionId, roots: ArtifactRoots(project: projectPath), artifactId: artifactId,
            offset: offset, length: length)
    }

    func prepare(client: UUID, sessionId: String, projectPath: String, artifactId: String) async -> [ServerMessage] {
        await prepare(client: client, sessionId: sessionId, roots: ArtifactRoots(project: projectPath), artifactId: artifactId)
    }
}
