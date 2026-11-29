import Foundation
import Testing
@testable import MCHost

/// `ProjectFiles.readRegularFile`: a regular file's bytes, an empty file included.
@Suite struct ProjectFilesReadTests {
    func bytes(_ result: Result<Data, ProjectFiles.Failure>) -> Data? {
        guard case .success(let data) = result else { return nil }
        return data
    }

    @Test func anEmptyFileReadsAsNoBytesAndAFullOneWhole() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-read-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = folder.appendingPathComponent("empty").path
        let full = folder.appendingPathComponent("full").path
        #expect(FileManager.default.createFile(atPath: empty, contents: Data()))
        #expect(FileManager.default.createFile(atPath: full, contents: Data("abc".utf8)))
        #expect(bytes(ProjectFiles.readRegularFile(empty)) == Data())
        #expect(bytes(ProjectFiles.readRegularFile(empty, refusingOver: 2)) == Data())
        #expect(bytes(ProjectFiles.readRegularFile(full)) == Data("abc".utf8))
        #expect(bytes(ProjectFiles.readRegularFile(full, refusingOver: 2)) == nil)
    }
}
