import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Temporary projects, listed the way the host lists them.
struct NavFleet {
    let members: [NavProject]

    init(_ names: [String]) throws {
        members = try names.map { try NavProject(name: $0) }
    }

    subscript(_ name: String) -> NavProject {
        members.first { $0.project.info.name == name }!
    }

    var infos: [ProjectInfo] { members.map(\.project.info) }

    /// A chat run that has no project of its own (the panel) and may look at `listed`.
    static func context(_ listed: [ProjectInfo], files: ProjectFiles? = nil) -> ToolContext {
        ToolContext(kind: .chat, files: files, projects: listed, project: { ProjectLookup.match($0, in: listed) })
    }

    var context: ToolContext { Self.context(infos) }

    func cleanup() {
        members.forEach { $0.cleanup() }
    }
}

/// `search_projects`: one search over several of the user's projects, each through its own confinement.
@Suite struct CrossProjectSearchTests {
    private func lines(_ result: Result<String, ToolRefusal>) throws -> [String] {
        try result.get().split(separator: "\n").map(String.init)
    }

    @Test func aProjectIsNamedExactlyOrRefused() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("a.txt", "x\n")
        let context = fleet.context
        let unknown = Result<String, ToolRefusal>.failure(ToolRefusal(ProjectLookup.unknownReason))
        #expect(CrossProjectSearch.run("x", names: ["../etc"], context: context) == unknown)
        for name in [fleet["alpha"].root, "alph", "", "-alpha", "alpha\n", String(repeating: "a", count: 129)] {
            #expect(CrossProjectSearch.run("x", names: [name], context: context) == unknown, "\(name)")
        }
        // One unknown name refuses the whole search: nothing is read on a guess.
        #expect(CrossProjectSearch.run("x", names: ["alpha", "nope"], context: context) == unknown)
        let twins = [ProjectInfo(name: "twin", path: fleet["alpha"].root), ProjectInfo(name: "Twin", path: fleet["beta"].root)]
        let twoTwins = NavFleet.context(twins)
        #expect(CrossProjectSearch.run("x", names: ["twin"], context: twoTwins) == .failure(ToolRefusal(ProjectLookup.ambiguousReason)))
        let many = (0..<13).map { _ in "alpha" }
        #expect(CrossProjectSearch.run("x", names: many, context: context) == .failure(ToolRefusal(CrossProjectSearch.tooManyProjects)))
        #expect(CrossProjectSearch.tooManyProjects == "refused: name at most 12 projects")
        let invalid = Result<String, ToolRefusal>.failure(ToolRefusal("invalid request: pattern must be one line of 1 to 200 characters"))
        for pattern in ["", "a\nb", String(repeating: "p", count: 201)] {
            #expect(CrossProjectSearch.run(pattern, names: nil, context: context) == invalid)
        }
        // A run that was given no projects finds none, and no name opens one.
        #expect(CrossProjectSearch.run("x", names: nil, context: ToolContext(kind: .chat)) == .success("(no matches in 0 projects)"))
        #expect(CrossProjectSearch.run("x", names: ["alpha"], context: ToolContext(kind: .chat)) == unknown)
    }

    @Test func matchesCarryTheirProjectAndStopAtThirty() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("Sources/A.swift", "import X\n\nlet token = load()\n")
        try fleet["beta"].write("t.txt", (0..<40).map { "token \($0)" }.joined(separator: "\n"))
        let context = fleet.context
        let lines = try lines(CrossProjectSearch.run("TOKEN", names: nil, context: context))
        #expect(lines.first == "alpha: Sources/A.swift:3: let token = load()")
        #expect(lines[1] == "beta: t.txt:1: token 0")
        #expect(lines.count <= 31)
        #expect(lines.count == 31 && lines.last == CrossProjectSearch.matchesStopped)
        // Named projects are searched in the order named; the thirtieth match ends the search.
        let named = try self.lines(CrossProjectSearch.run("token", names: ["BETA", "alpha"], context: context))
        #expect(named.count == 31 && named.dropLast().allSatisfy { $0.hasPrefix("beta: t.txt:") })
        // A project named twice is searched once.
        #expect(try self.lines(CrossProjectSearch.run("token", names: ["alpha", "Alpha"], context: context))
            == ["alpha: Sources/A.swift:3: let token = load()"])
        // No names is not "all": nothing is searched by default.
        #expect(CrossProjectSearch.run("token", names: [], context: context) == .failure(ToolRefusal(CrossProjectSearch.noProjects)))
        #expect(CrossProjectSearch.noProjects == "refused: name the projects to search, or pass all: true")
        #expect(CrossProjectSearch.run("zzz", names: nil, context: context) == .success("(no matches in 2 projects)"))
    }

    @Test func eachProjectAndTheWholeSearchHaveAByteCeiling() throws {
        let fleet = try NavFleet(["alpha", "beta", "gamma"])
        defer { fleet.cleanup() }
        // 5 MiB in alpha: its search stops at 4 MiB, before the needle, and beta is still searched.
        let filler = String(repeating: "filler line 123\n", count: (1 << 20) / 16)
        for name in ["a", "b", "c", "d", "e"] {
            try fleet["alpha"].write("big/\(name).txt", filler)
        }
        try fleet["alpha"].write("z.txt", "needle\n")
        try fleet["beta"].write("b.txt", "needle\n")
        let two = NavFleet.context([fleet["alpha"].project.info, fleet["beta"].project.info])
        #expect(CrossProjectSearch.run("needle", names: nil, context: two)
            == .success("beta: b.txt:1: needle\n" + CrossProjectSearch.stopped("alpha")))
        #expect(CrossProjectSearch.stopped("alpha").hasPrefix("(alpha: search stopped"))
        // The whole search: 1000 bytes in alpha, the 500 left in beta (b.txt, then part of big/a.txt),
        // and gamma is not opened.
        try fleet["beta"].write("big/a.txt", String(repeating: "filler line\n", count: 100))
        try fleet["gamma"].write("b.txt", "needle\n")
        let found = CrossProjectSearch.run("needle", names: ["alpha", "beta", "gamma"], context: fleet.context, perProject: 1_000, total: 1_500)
        #expect(try lines(found) == [
            "beta: b.txt:1: needle", CrossProjectSearch.stopped("alpha"), CrossProjectSearch.stopped("beta"),
            CrossProjectSearch.allStopped,
        ])
        #expect(CrossProjectSearch.run("zzz", names: ["alpha"], context: fleet.context, perProject: 1_000, total: 1_500)
            == .success("(no matches in 1 project)\n" + CrossProjectSearch.stopped("alpha")))
    }

    @Test func aProjectWhoseFolderHasGoneIsSaidNotCounted() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["beta"].write("b.txt", "needle\n")
        // Found by name, then its folder disappears before the search reaches it.
        let alpha = fleet["alpha"]
        let infos = fleet.infos
        var context = NavFleet.context(infos)
        context.project = { name in name == "alpha" ? .found(alpha.project.info, alpha.files) : ProjectLookup.match(name, in: infos) }
        try FileManager.default.removeItem(atPath: alpha.root)
        #expect(CrossProjectSearch.run("needle", names: nil, context: context)
            == .success("beta: b.txt:1: needle\n(alpha: not searched: not found)"))
        #expect(CrossProjectSearch.run("needle", names: ["alpha"], context: context)
            == .success("(no matches in 0 projects)\n(alpha: not searched: not found)"))
    }

    @Test func noProjectIsStartedOnceTheTimeIsUp() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("a.txt", "needle\n")
        try fleet["beta"].write("b.txt", "needle\n")
        #expect(CrossProjectSearch.run("needle", names: nil, context: fleet.context, overdue: { true })
            == .success("(no matches in 0 projects)\n" + CrossProjectSearch.allStopped))
        // Asked before alpha, before its one file, then before beta.
        var asked = 0
        let found = CrossProjectSearch.run("needle", names: nil, context: fleet.context) {
            asked += 1
            return asked > 2
        }
        #expect(found == .success("alpha: a.txt:1: needle\n" + CrossProjectSearch.allStopped))
    }

    @Test func atMostTwelveProjectsAreSearched() throws {
        let fleet = try NavFleet((0..<14).map { String(format: "p%02d", $0) })
        defer { fleet.cleanup() }
        for member in fleet.members {
            try member.write("n.txt", "needle\n")
        }
        let lines = try lines(CrossProjectSearch.run("needle", names: nil, context: fleet.context))
        #expect(lines.dropLast() == (0..<12).map { String(format: "p%02d: n.txt:1: needle", $0) })
        #expect(lines.last == CrossProjectSearch.notSearched(2))
        #expect(CrossProjectSearch.notSearched(2) == "(2 more listed projects were not searched: name the ones to search)")
        // Named, the last two are reachable.
        #expect(try self.lines(CrossProjectSearch.run("needle", names: ["p12", "p13"], context: fleet.context))
            == ["p12: n.txt:1: needle", "p13: n.txt:1: needle"])
    }

    @Test func aListedProjectThatCannotBeOpenedIsSkippedAndSaid() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("a.txt", "needle\n")
        try fleet["beta"].write("b.txt", "needle\n")
        let listed = [
            fleet["alpha"].project.info, ProjectInfo(name: "twin", path: fleet["beta"].root),
            ProjectInfo(name: "TWIN", path: fleet["beta"].root), ProjectInfo(name: "gone", path: fleet["alpha"].root + "/missing"),
        ]
        #expect(try lines(CrossProjectSearch.run("needle", names: nil, context: NavFleet.context(listed)))
            == ["alpha: a.txt:1: needle", CrossProjectSearch.skipped(3)])
        #expect(CrossProjectSearch.skipped(3) == "(3 listed projects were skipped: a shared name, a folder listed twice, or one that cannot be opened)")
    }

    @Test func secretsGitDataAndLinksOfAnotherProjectAreNeverSearched() throws {
        let fleet = try NavFleet(["alpha", "beta"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("a.txt", "needle in alpha\n")
        try fleet["beta"].write(".env", "NEEDLE=hunter2\n")
        try fleet["beta"].write(".git/config", "needle\n")
        try fleet["beta"].write("keys/server.pem", "needle\n")
        try fleet["beta"].link("peek.txt", to: fleet["alpha"].root + "/a.txt")
        try fleet["beta"].link("peek", to: fleet["alpha"].root)
        #expect(mkfifo(fleet["beta"].root + "/pipe", 0o600) == 0)
        #expect(CrossProjectSearch.run("needle", names: nil, context: fleet.context) == .success("alpha: a.txt:1: needle in alpha"))
        #expect(CrossProjectSearch.run("needle", names: ["beta"], context: fleet.context) == .success("(no matches in 1 project)"))
    }

    @Test func aProjectsNameIsShownAsOneCleanBoundedLabel() throws {
        let fleet = try NavFleet(["alpha"])
        defer { fleet.cleanup() }
        try fleet["alpha"].write("a.txt", "needle\n")
        let hostile = "al\u{202E}pha\nother: forged.txt:1: needle\u{1B}[0m"
        let listed = [ProjectInfo(name: hostile, path: fleet["alpha"].root)]
        let found = try CrossProjectSearch.run("needle", names: nil, context: NavFleet.context(listed)).get()
        #expect(found == "alpha other: forged.txt:1: needle[0m: a.txt:1: needle")
        let long = [ProjectInfo(name: String(repeating: "n", count: 200), path: fleet["alpha"].root)]
        let cut = try CrossProjectSearch.run("needle", names: nil, context: NavFleet.context(long)).get()
        #expect(cut == String(repeating: "n", count: 125) + "…: a.txt:1: needle")
        // A folder listed under two names is searched once, and a name longer than a folder's is no project's.
        let twice = [fleet["alpha"].project.info, ProjectInfo(name: "again", path: fleet["alpha"].root)]
        #expect(CrossProjectSearch.run("needle", names: nil, context: NavFleet.context(twice))
            == .success("alpha: a.txt:1: needle\n" + CrossProjectSearch.skipped(1)))
        let endless = [ProjectInfo(name: String(repeating: "n", count: 256), path: fleet["alpha"].root)]
        #expect(CrossProjectSearch.run("needle", names: nil, context: NavFleet.context(endless))
            == .success("(no matches in 0 projects)\n" + CrossProjectSearch.skipped(1)))
    }
}
