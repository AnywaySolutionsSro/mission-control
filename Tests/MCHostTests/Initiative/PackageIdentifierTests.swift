import Foundation
import Testing
@testable import MCHost

@Suite struct PackageIdentifierTests {
    @Test func ordinaryNamesAndVersionsParse() {
        for name in ["ripgrep", "python@3.12", "@anthropic-ai/claude-code", "node-gyp", "c++", "a"] {
            #expect(PackageName.parse(name) == name)
        }
        #expect(PackageName.parse("hashicorp/tap/terraform", allowsTap: true) == "hashicorp/tap/terraform")
        #expect(PackageName.parse("owner/terraform", allowsTap: true) == "owner/terraform")
        #expect(PackageName.parse("ripgrep", allowsTap: true) == "ripgrep")
        for version in ["14.1.0_1", "1", "2.1.340", "1.0.0-beta.1+build", "1.2~3", "latest"] {
            #expect(PackageVersion.parse(version) == version)
        }
        #expect(PackageVersion.parse(String(repeating: "1", count: 64)) != nil)
        #expect(PackageName.parse(String(repeating: "a", count: 128)) != nil)
    }

    @Test func hostileNamesAndVersionsAreDropped() {
        let bad = [
            "", "-g", "--formula=x", "a; rm -rf ~", "$(x)", "a b", "a\nb", "../x", "A",
            String(repeating: "a", count: 200), "hashicorp/tap/terraform", "`x`", "a|b", "é", "a\u{0}",
        ]
        for name in bad { #expect(PackageName.parse(name) == nil) }
        for version in ["", "-1", "1.0 && x", "1\n2", String(repeating: "1", count: 65), "1;2", "１", ".1"] {
            #expect(PackageVersion.parse(version) == nil)
        }
    }

    @Test func aTapNeedsTheFlagAndAtMostTwoSafeSegments() {
        for bad in ["a/b/c/d", "../tap/x", "-x/tap/y", "Owner/tap/x", "owner//x", "/x", "owner/tap/", "@scope/tap/x"] {
            #expect(PackageName.parse(bad, allowsTap: true) == nil)
        }
        #expect(PackageName.parse("owner/x") == nil)
    }

    @Test func aHugeOrNonASCIIValueIsRejectedBeforeMatching() {
        #expect(PackageName.parse(String(repeating: "a", count: 5_000)) == nil)
        #expect(PackageName.parse(String(repeating: "a", count: 5_000), allowsTap: true) == nil)
        #expect(PackageVersion.parse(String(repeating: "1", count: 5_000)) == nil)
        #expect(PackageName.parse("rip\u{212A}rep") == nil)
        #expect(PackageVersion.parse("1.\u{0661}") == nil)
    }

    @Test func toolsComeOnlyFromFixedCandidatePaths() {
        #expect(ToolLocator.candidates["brew"] == ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
        for paths in ToolLocator.candidates.values { #expect(paths.allSatisfy { $0.hasPrefix("/") }) }
        let intel = ToolLocator(isExecutable: { $0.hasPrefix("/usr/local/") })
        #expect(intel.locate("brew") == URL(fileURLWithPath: "/usr/local/bin/brew"))
        #expect(intel.locate("python3") == URL(fileURLWithPath: "/usr/local/bin/python3"))
        #expect(intel.locate("git") == nil)
        #expect(ToolLocator(isExecutable: { _ in false }).locate("npm") == nil)
        // The default only asks the file system whether the file is executable; it runs nothing.
        #expect(ToolLocator().isExecutable("/bin/sh"))
        #expect(!ToolLocator().isExecutable("/nonexistent/octopod-tool"))
    }
}
