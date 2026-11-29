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

    @Test func eachManagerNarrowsTheSharedPattern() {
        // brew: no scope; taps, `@` and `+` allowed.
        #expect(PackageName.parse("@x/y", for: .brew) == nil)
        for name in ["python@3.12", "c++", "a@b", "a+b", "hashicorp/tap/terraform"] { #expect(PackageName.parse(name, for: .brew) == name) }
        // npm and pnpm: an optional scope, then no `@` or `+`.
        for bad in ["a@b", "a+b", "@x/a@b", "@x/a+b", "", "owner/tap/x"] { #expect(PackageName.parse(bad, for: .node) == nil) }
        for name in ["@x/y", "node-gyp", "@anthropic-ai/claude-code"] { #expect(PackageName.parse(name, for: .node) == name) }
        // Nothing but slashes leaves no last part: the whole text is checked, and refused.
        for bad in ["/", "//"] { #expect(PackageName.parse(bad, for: .node) == nil) }
        // pip: `[a-z0-9][a-z0-9._-]*`.
        for bad in ["a@b", "a+b", "@x/y", "", "x/y", "-a"] { #expect(PackageName.parse(bad, for: .pip) == nil) }
        #expect(PackageName.parse("py.yaml_x-1", for: .pip) == "py.yaml_x-1")
    }

    @Test func aTrailingOrLeadingNewlineIsHostile() {
        for bad in ["ripgrep\n", "\nripgrep", "ripgrep\r\n", "ripgrep\r", "ripgrep "] {
            #expect(PackageName.parse(bad) == nil)
            #expect(PackageName.parse(bad, allowsTap: true) == nil)
            for manager in [PackageName.Manager.brew, .node, .pip] { #expect(PackageName.parse(bad, for: manager) == nil) }
        }
        for bad in ["1.0\n", "\n1.0", "1.0\r\n", "1.0 "] {
            #expect(PackageVersion.parse(bad) == nil)
            #expect(PackageVersion.parse(bad, allowsComma: true) == nil)
        }
    }

    @Test func onlyACaskVersionMayHoldAComma() {
        #expect(PackageVersion.parse("4.30.0,149282", allowsComma: true) == "4.30.0,149282")
        #expect(PackageVersion.parse("4.30.0,149282") == nil)
        #expect(PackageVersion.parse(",1", allowsComma: true) == nil)
        #expect(PackageVersion.parse("1.0 && x", allowsComma: true) == nil)
    }

    @Test func toolsComeOnlyFromFixedCandidatePaths() {
        #expect(ToolLocator.candidates["brew"] == ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
        for paths in ToolLocator.candidates.values { #expect(paths.allSatisfy { $0.hasPrefix("/") }) }
        let intel = ToolLocator(isExecutable: { $0.hasPrefix("/usr/local/") })
        #expect(intel.locate("brew") == URL(fileURLWithPath: "/usr/local/bin/brew"))
        #expect(intel.locate("python3") == URL(fileURLWithPath: "/usr/local/bin/python3"))
        // Never the `/usr/bin/python3` stub, which opens an install dialog without the CLTs.
        #expect(!ToolLocator.candidates.values.joined().contains("/usr/bin/python3"))
        #expect(intel.locate("git") == nil)
        #expect(ToolLocator(isExecutable: { _ in false }).locate("npm") == nil)
        // The default only asks the file system whether the file is executable; it runs nothing.
        #expect(ToolLocator().isExecutable("/bin/sh"))
        #expect(!ToolLocator().isExecutable("/nonexistent/octopod-tool"))
    }
}
