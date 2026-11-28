import Foundation
import Testing
@testable import MCCore

/// `reviewPlace`: project only (no toolchain roots), symlinks resolved, secrets sensitive.
@Suite struct ReadScopeReviewTests {
    @Test func projectOnly() throws {
        let tmp = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)))
        let base = tmp.appendingPathComponent("mccore-review-\(UUID().uuidString.prefix(8))")
        let project = base.appendingPathComponent("project")
        let home = base.appendingPathComponent("home")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: project.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(atPath: project.appendingPathComponent("usr").path, withDestinationPath: "/usr/bin")

        let scope = ReadScope(projectRoot: project, cwd: project, home: home.path)
        #expect(scope.reviewPlace(of: "a.txt") == .allowed)
        #expect(scope.reviewPlace(of: project.appendingPathComponent("a.txt").path) == .allowed)
        #expect(scope.reviewPlace(of: "/usr/bin/true") == .outside)
        #expect(scope.reviewPlace(of: "usr/true") == .outside)
        #expect(scope.reviewPlace(of: home.appendingPathComponent(".ssh/id").path) == .sensitive)
    }
}
