import Testing
@testable import MCCore

@Suite struct ShellSplitterTests {
    @Test func splitsPlainWords() {
        #expect(ShellSplitter.segments("ls -la  src\tdocs") == [["ls", "-la", "src", "docs"]])
    }

    @Test func removesPosixQuoting() {
        #expect(ShellSplitter.segments(#"echo 'a b' "c d" e\ f"#) == [["echo", "a b", "c d", "e f"]])
        #expect(ShellSplitter.segments(#"g"i"t p'u'sh"#) == [["git", "push"]])
        #expect(ShellSplitter.segments(#"echo '' """#) == [["echo", "", ""]])
        #expect(ShellSplitter.segments(#"echo 'a\b' "\$\`\"\\\x""#) == [["echo", #"a\b"#, #"$`"\\x"#]])
        #expect(ShellSplitter.segments(#"echo "a\"#) == nil)
    }

    @Test(arguments: [";", " && ", " || ", " | ", " & ", " |& ", "\n", " ;\n\n "])
    func splitsOnEachOperator(_ op: String) {
        #expect(ShellSplitter.segments("ls -a\(op)git push") == [["ls", "-a"], ["git", "push"]])
    }

    @Test func toleratesTrailingSeparatorsAndBlankLines() {
        #expect(ShellSplitter.segments("\n\nls;\n") == [["ls"]])
        #expect(ShellSplitter.segments("make test &") == [["make", "test"]])
        #expect(ShellSplitter.segments("ls |\n  wc -l") == [["ls"], ["wc", "-l"]])
        #expect(ShellSplitter.segments("") == [])
        #expect(ShellSplitter.segments("  \t ") == [])
    }

    @Test func skipsComments() {
        #expect(ShellSplitter.segments("ls # rm -rf /") == [["ls"]])
        #expect(ShellSplitter.segments("ls #'\ngit push") == [["ls"], ["git", "push"]])
        #expect(ShellSplitter.segments("echo a#b") == [["echo", "a#b"]])
        #expect(ShellSplitter.segments("# only a comment") == [])
    }

    @Test func joinsLineContinuations() {
        #expect(ShellSplitter.segments("git \\\npush") == [["git", "push"]])
        #expect(ShellSplitter.segments("echo \"a\\\nb\"") == [["echo", "ab"]])
    }

    @Test func keepsRedirectionOperatorsAsTokens() {
        #expect(ShellSplitter.segments("ls > out") == [["ls", ">", "out"]])
        #expect(ShellSplitter.segments("ls 2>&1 | wc") == [["ls", "2>&", "1"], ["wc"]])
        #expect(ShellSplitter.segments("ls &>x") == [["ls", "&>", "x"]])
        #expect(ShellSplitter.segments("echo x>>y") == [["echo", "x", ">>", "y"]])
        #expect(ShellSplitter.segments("cat <in") == [["cat", "<", "in"]])
        #expect(ShellSplitter.segments(#"echo "2">x"#) == [["echo", "2", ">", "x"]])
        #expect(ShellSplitter.segments("> out") == [[">", "out"]])
    }

    @Test func keepsExpansionsAsLiteralText() {
        #expect(ShellSplitter.segments("echo $HOME *.swift ${X} [ a ]") == [["echo", "$HOME", "*.swift", "${X}", "[", "a", "]"]])
    }

    @Test func marksDynamicWords() throws {
        let segment = try #require(ShellSplitter.parse(#"echo $A "$B" '$C' *.c [ =ls a{b,c} x \$y"#)?.first)
        #expect(segment.words.map(\.isDynamic) == [false, true, true, false, true, false, true, true, false, false])
    }

    @Test func detectsRedirections() throws {
        let segments = try #require(ShellSplitter.parse("ls > x; ls"))
        #expect(segments.map(\.hasRedirection) == [true, false])
        #expect(segments[0].words.map(\.value) == ["ls", "x"])
    }

    @Test func detectsAssignments() throws {
        let words = try #require(ShellSplitter.parse("A=1 _b+=2 c9=x =x 1a=2 a-b=3 a")?.first?.words)
        #expect(words.map(\.isAssignment) == [true, true, true, false, false, false, false])
    }

    @Test(arguments: [
        "$(echo git) push", "echo \"$(date)\"", "echo `date`", "echo \"`date`\"",
        "cat <(ls)", "tee >(wc)", "cat <<EOF\nx\nEOF", "cat <<< x", "eval git push", "ls; eval x",
        "echo 'abc", "echo \"abc", "echo abc\\", "(git push)", "ls )", "ls\u{0}rm",
        "; ls", "ls && ; x", "ls ;; x", "ls &&", "ls |", "ls || \n", "ls | | wc",
    ])
    func returnsNilForUnmodelableInput(_ command: String) {
        #expect(ShellSplitter.segments(command) == nil)
    }
}
