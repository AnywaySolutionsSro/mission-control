import Foundation
import MCProtocol
@testable import MCHost

/// Reads the Codex wire fixtures in `Fixtures/agentscript/codex/`.
enum CodexFixture {
    static func lines(_ name: String) throws -> [Data] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agentscript/codex/\(name).jsonl")
        let data = try Data(contentsOf: url)
        return data.split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }

    static func messages(_ name: String) throws -> [JSONRPCMessage] {
        try lines(name).compactMap { JSONRPCMessage.decode($0) }
    }
}
