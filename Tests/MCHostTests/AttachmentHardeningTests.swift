import CoreGraphics
import Foundation
import ImageIO
import MCProtocol
import Testing
import UniformTypeIdentifiers
@testable import MCHost

/// W4-SEC2: attachments that name a secret, and images built to hurt the decoder.
@Suite(.timeLimit(.minutes(2))) struct AttachmentHardeningTests {
    // MARK: Secrets

    @Test(arguments: [".env", "prod.env", "id_rsa", "id_ed25519.pub", "credentials.json", "server.pem", "/Users/me/.aws/id_ecdsa"])
    func aFileNamedLikeASecretIsNeverStored(_ name: String) async throws {
        let hash = Data("x".utf8).sha256Hex
        let refusal = try #require(AttachmentService.check(sessionId: "s-1", name: name, sizeBytes: 1, sha256: hash))
        #expect(refusal.code == .unsupported)
        #expect(refusal.message == AttachmentService.sensitiveMessage)
        try await withRig { rig in
            #expect(await rig.error(rig.upload(Data("SECRET=1".utf8), name: name)) == .unsupported)
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-1").path))
        }
    }
}
