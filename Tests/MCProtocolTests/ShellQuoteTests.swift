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
}
