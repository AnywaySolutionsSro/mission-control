import Foundation
import Testing
@testable import MCHost

/// The grammar of a revision the model may name (spec §6.1).
@Suite struct GitRefTests {
    @Test func ordinaryNamesParse() {
        for ok in ["HEAD", "main", "feat/login-2", "v1.2.0", "HEAD~3", "main~120", "a1b2c3d", "a_b", String(repeating: "a", count: 40),
                   String(repeating: "a", count: 200)] {
            #expect(GitRef.parse(ok) == ok)
        }
    }

    @Test func optionsRangesAndRevisionSyntaxAreRefused() {
        let hostile = [
            "", "-n", "--output=/tmp/x", "a..b", "a...b", "HEAD@{1}", "@{upstream}", ".hidden", "a//b", "a/", "x.lock", "a b",
            "a\nb", "a\u{0}b", "HEAD~1234", "HEAD~", "HEAD~x", "~1", "HEAD~1~2", "HEAD^", "HEAD^@", "HEAD^!", "HEAD^-", "HEAD^{tree}",
            ":a.txt", ":0:a.txt", ":/text", "HEAD:a.txt", "é", "a\u{301}", "🙂", "a\u{202e}b", "a\u{1b}[31m", "a*", "a?", "a[b]",
            "a\\b", "~", "/", "/abs", "..", String(repeating: "a", count: 201), String(repeating: "a", count: 198) + "~12",
        ]
        for bad in hostile {
            #expect(GitRef.parse(bad) == nil, "\(bad.debugDescription) parsed")
        }
    }

    @Test func theLimitCountsTheWholeValue() {
        #expect(GitRef.parse(String(repeating: "a", count: 197) + "~12") != nil)
        #expect(GitRef.parse(String(repeating: "a", count: 100_000)) == nil)
    }
}
