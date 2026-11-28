import Foundation
import MCProtocol

/// Parses `gh pr view --json …` output. GitHub's data is untrusted (titles and check names
/// are anyone's text): every field is type-checked, text is sanitized and bounded, links
/// must be `https://github.com/…`, and the number of checks is capped.
enum GitHubParser {
    static let maxTitle = 160
    static let maxCheckName = 80
    static let maxChecks = 50
    static let maxNumber = 10_000_000

    struct PullRequest: Equatable {
        let info: PullRequestInfo
        let checks: [CICheck]
    }

    static func pullRequest(_ data: Data) -> PullRequest? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .number(let rawNumber)? = json["number"],
              rawNumber.rounded() == rawNumber, rawNumber >= 1, rawNumber <= Double(maxNumber),
              let title = json["title"]?.stringValue
        else { return nil }
        let info = PullRequestInfo(
            number: Int(rawNumber),
            title: TextSanitizer.plain(title, maxLength: maxTitle),
            state: state(json["state"]?.stringValue, isDraft: json["isDraft"] == .bool(true)),
            url: GitHubURL.checked(json["url"]?.stringValue),
            reviewDecision: review(json["reviewDecision"]?.stringValue),
            mergeable: mergeable(json["mergeable"]?.stringValue)
        )
        return PullRequest(info: info, checks: checks(json["statusCheckRollup"]))
    }

    /// A GitHub repository as `gh repo view --json nameWithOwner,visibility` names it.
    struct Repository: Equatable {
        /// `owner/name`, each part `[A-Za-z0-9._-]` and never starting with `-`.
        let name: String
        let isPublic: Bool

        /// What a preview shows: who would see the pull request.
        var shown: String {
            name + " on GitHub (" + (isPublic ? "public: anyone can read it" : "not public") + ")"
        }
    }

    static let maxRepositoryName = 140

    /// nil unless the name is a plain `owner/name`. Anything but `PRIVATE` or `INTERNAL`
    /// reads as public: the cautious answer when GitHub says something new.
    static func repository(_ data: Data) -> Repository? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let name = json["nameWithOwner"]?.stringValue, name.utf8.count <= maxRepositoryName
        else { return nil }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && !part.hasPrefix("-") && part.unicodeScalars.allSatisfy(plain.contains)
        }) else { return nil }
        let visibility = json["visibility"]?.stringValue
        return Repository(name: name, isPublic: visibility != "PRIVATE" && visibility != "INTERNAL")
    }

    static func state(_ raw: String?, isDraft: Bool) -> PullRequestState {
        switch raw {
        case "OPEN": isDraft ? .draft : .open
        case "MERGED": .merged
        case "CLOSED": .closed
        default: .unknown
        }
    }

    static func review(_ raw: String?) -> ReviewDecision {
        switch raw {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "REVIEW_REQUIRED": .reviewRequired
        default: .none
        }
    }

    static func mergeable(_ raw: String?) -> Mergeability {
        switch raw {
        case "MERGEABLE": .mergeable
        case "CONFLICTING": .conflicting
        default: .unknown
        }
    }

    /// Check runs (`name`, `status`, `conclusion`, `detailsUrl`) and commit statuses
    /// (`context`, `state`, `targetUrl`), in GitHub's order, at most `maxChecks`.
    static func checks(_ rollup: JSONValue?) -> [CICheck] {
        guard case .array(let items)? = rollup else { return [] }
        return Array(items.lazy.compactMap(check).prefix(maxChecks))
    }

    private static func check(_ item: JSONValue) -> CICheck? {
        guard let name = item["name"]?.stringValue ?? item["context"]?.stringValue else { return nil }
        let state: CheckState
        if let status = item["status"]?.stringValue {
            state = status == "COMPLETED" ? conclusion(item["conclusion"]?.stringValue) : .pending
        } else {
            state = commitStatus(item["state"]?.stringValue)
        }
        return CICheck(
            name: TextSanitizer.plain(name, maxLength: maxCheckName),
            state: state,
            url: GitHubURL.checked(item["detailsUrl"]?.stringValue ?? item["targetUrl"]?.stringValue)
        )
    }

    static func conclusion(_ raw: String?) -> CheckState {
        switch raw {
        case "SUCCESS": .passed
        case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": .failed
        case "SKIPPED", "NEUTRAL", "STALE": .skipped
        default: .unknown
        }
    }

    static func commitStatus(_ raw: String?) -> CheckState {
        switch raw {
        case "SUCCESS": .passed
        case "FAILURE", "ERROR": .failed
        case "PENDING", "EXPECTED": .pending
        default: .unknown
        }
    }

    /// The pull request address `gh pr create` prints (its last `https://github.com/` line).
    static func createdURL(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { GitHubURL.isAllowed($0) }
    }
}
