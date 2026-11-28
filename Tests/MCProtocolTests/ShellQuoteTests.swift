import Testing
@testable import MCProtocol

@Suite struct ShellQuoteTests {
    @Test func quotesSingleQuotesAndSpaces() {
        #expect(ShellQuote.quote("a'b c") == "'a'\\''b c'")
    }

    @Test func quotesEmptyAndPlainStrings() {
        #expect(ShellQuote.quote("") == "''")
        #expect(ShellQuote.quote("/Users/me/Library/Application Support/MissionControl/control.sock")
            == "'/Users/me/Library/Application Support/MissionControl/control.sock'")
        #expect(ShellQuote.quote("$(rm -rf /);`x`") == "'$(rm -rf /);`x`'")
    }

    @Test(arguments: [
        "/Users/x/Library/Application Support/MissionControl/control.sock",
        "a", "host.local:22", "user@host", "a+b-c_d", String(repeating: "a", count: 1024),
    ])
    func safeRemoteArguments(_ s: String) {
        #expect(ShellQuote.isSafeRemoteArgument(s))
    }

    @Test(arguments: [
        "", "'", "\\", "\n", "\u{0}", "$HOME", "`x`", "\"", "a;b", "é",
        "~/Library/Application Support/MissionControl/control.sock",
        String(repeating: "a", count: 1025),
    ])
    func unsafeRemoteArguments(_ s: String) {
        #expect(!ShellQuote.isSafeRemoteArgument(s))
    }
}
