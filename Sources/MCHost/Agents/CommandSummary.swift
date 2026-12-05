import Foundation

/// Whether a command tool call's one-line summary is the whole command the agent ran
/// (`ToolCall.summaryIsWhole`). The summary is sanitized, cut and kept to one line, so only
/// a command that survives all of it unchanged is whole: one line, no `$'…'` quoting (whose
/// escapes a summary cannot show), and the same bytes as the summary once the command's
/// leading and trailing spaces are set aside. Anything else is not, and a reader treats the
/// summary as part of the command.
enum CommandSummary {
    static func isWhole(_ raw: String, summary: String) -> Bool {
        guard !raw.contains(where: \.isNewline), !raw.contains("$'") else { return false }
        return raw.trimmingCharacters(in: .whitespaces).utf8.elementsEqual(summary.utf8)
    }
}
