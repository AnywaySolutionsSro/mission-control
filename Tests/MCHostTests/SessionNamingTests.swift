import Testing
@testable import MCHost

@Test func basicName() {
    #expect(SessionNaming.name(project: "my-project", id: "ABCDEF123456") == "my-project-abcdef")
}

@Test func slugifiesAndCollapses() {
    #expect(SessionNaming.name(project: "  My_Cool  Project!! v2 ", id: "a1b2c3d4") == "my-cool-project-v2-a1b2c3")
}

@Test func nonAsciiAndShellCharactersBecomeDashes() {
    #expect(SessionNaming.name(project: "é;$(rm -rf)/x.y", id: "abc123") == "rm-rf-x-y-abc123")
}

@Test func truncatesProjectToFortyCharacters() {
    let name = SessionNaming.name(project: String(repeating: "a", count: 100), id: "abcdef")
    #expect(name == String(repeating: "a", count: 40) + "-abcdef")
}

@Test func truncationDoesNotLeaveTrailingDash() {
    let project = String(repeating: "a", count: 39) + " b"
    #expect(SessionNaming.name(project: project, id: "abcdef") == String(repeating: "a", count: 39) + "-abcdef")
}

@Test func emptyProjectFallsBack() {
    #expect(SessionNaming.name(project: "!!!", id: "abcdef") == "session-abcdef")
    #expect(SessionNaming.name(project: "", id: "abcdef") == "session-abcdef")
}

@Test func shortOrDirtyIdIsFiltered() {
    #expect(SessionNaming.name(project: "p", id: "ab") == "p-ab")
    #expect(SessionNaming.name(project: "p", id: "-a-b-c-d-e-f-g") == "p-abcdef")
}

@Test func emptyIdHasNoSuffix() {
    #expect(SessionNaming.name(project: "p", id: "") == "p")
    #expect(SessionNaming.name(project: "p", id: "--") == "p")
}

@Test func resultIsAlwaysSafe() {
    let name = SessionNaming.name(project: "Ünï/cödé ../..", id: "ÄÖÜ-xyz-123")
    #expect(name.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
    #expect(name.count <= 47)
}
