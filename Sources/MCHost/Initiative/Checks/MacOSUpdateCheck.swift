import Foundation
import MCProtocol

/// The macOS update check (spec §17.1): `softwareupdate --list` on the Studio, read-only.
/// Each listed update becomes one suggestion whose only action opens System Settings →
/// Software Update; Octopod never installs one (ruling R36). The output is untrusted: a
/// label, title or version outside its pattern drops that update.
enum MacOSUpdateCheck {
    /// The system tool, at its fixed path: never looked up.
    static let executable = "/usr/sbin/softwareupdate"
    /// List only. Never `--install`, `--download` or anything run with `sudo`.
    static let arguments = ["--list"]
    /// `softwareupdate` asks Apple's servers, which can be slow.
    static let timeout: TimeInterval = 180
    /// How often the service runs the check.
    static let interval: TimeInterval = 86_400
    /// The most updates one run reports.
    static let maxUpdates = 20

    /// A label or a title: plain ASCII words, starting with a letter or a digit, so it can
    /// never be read as an option.
    private static var namePattern: Regex<Substring> { /[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,127}/ }
    /// A version, e.g. `15.7.2` or `26.1 (a)` (a Rapid Security Response).
    private static var versionPattern: Regex<Substring> { /[0-9A-Za-z][0-9A-Za-z ._()+-]{0,63}/ }

    private static let labelPrefix = "* Label:"
    private static let titlePrefix = "Title:"
    private static let versionField = ", Version:"

    /// One update as the tool lists it, after validation.
    private struct Update {
        let label: String
        let title: String
        let version: String
        let recommended: Bool
        let restarts: Bool
    }

    /// The suggestions in `output`, in the tool's order: at most `maxUpdates`, one per label.
    /// `"No new software available."` and any line that is neither a label nor its title
    /// yield nothing.
    static func parse(_ output: String) -> [SuggestionFact] {
        parseCounting(output).facts
    }

    /// `parse`, with the number of listed updates that were dropped (a label, title or
    /// version outside its pattern, a repeated label, a label with no title), for the log.
    /// Reading stops once `maxUpdates` are kept: what follows is neither kept nor counted.
    static func parseCounting(_ output: String) -> (facts: [SuggestionFact], dropped: Int) {
        var updates: [Update] = []
        var labels: Set<String> = []
        var listed = 0
        var pendingLabel: String?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(labelPrefix) {
                guard updates.count < maxUpdates else { break }
                listed += 1
                pendingLabel = clean(line.dropFirst(labelPrefix.count), as: namePattern)
            } else if line.hasPrefix(titlePrefix), let label = pendingLabel {
                pendingLabel = nil
                guard !labels.contains(label),
                      let update = update(label: label, line: line.dropFirst(titlePrefix.count))
                else { continue }
                labels.insert(label)
                updates.append(update)
            }
        }
        return (updates.map(fact), listed - updates.count)
    }

    /// The update a `Title:` line describes, e.g. `macOS Sequoia 15.7.2, Version: 15.7.2,
    /// Size: 6543210KiB, Recommended: YES, Action: restart,`.
    private static func update(label: String, line: Substring) -> Update? {
        guard let field = line.range(of: versionField) else { return nil }
        let rest = line[field.upperBound...]
        let versionText = rest.prefix { $0 != "," }
        guard let title = clean(line[..<field.lowerBound], as: namePattern),
              let version = clean(versionText, as: versionPattern)
        else { return nil }
        let flags = rest.dropFirst(versionText.count)
        return Update(label: label, title: title, version: version,
                      recommended: flags.contains("Recommended: YES"), restarts: flags.contains("Action: restart"))
    }

    /// `text` with its spaces collapsed, if it then matches `pattern` whole.
    private static func clean(_ text: Substring, as pattern: Regex<Substring>) -> String? {
        let collapsed = text.split(separator: " ").joined(separator: " ")
        return collapsed.wholeMatch(of: pattern) == nil ? nil : collapsed
    }

    private static func fact(_ update: Update) -> SuggestionFact {
        let named = update.title.hasSuffix(" " + update.version)
            || update.title.split(separator: " ").contains { $0 == update.version }
        let name = named ? update.title : "\(update.title) \(update.version)"
        let urgent = [update.title, update.label].contains { $0.contains("Security") || $0.contains("Rapid") }
        let urgency: Suggestion.Urgency = urgent ? .urgent : update.recommended ? .soon : .info
        let restart = update.restarts ? " The Studio restarts." : ""
        return SuggestionFact(
            kind: .macOSUpdate, subject: update.label, projectPath: nil, title: "\(name) is available",
            detail: "Install it in System Settings → Software Update on the Studio.\(restart)",
            urgency: urgency, facts: update.version, action: .openSoftwareUpdate)
    }
}
