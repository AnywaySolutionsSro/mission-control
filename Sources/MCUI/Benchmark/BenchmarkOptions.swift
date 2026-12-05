import Foundation

/// The laptop benchmark's launch arguments (`--octopod-benchmark scroll`, LOOP1). Without
/// the flag there is no benchmark and the app behaves as always.
///
/// `open -a Octopod --args --octopod-benchmark scroll [--benchmark-session <id>]
/// [--benchmark-seconds <5…300>] [--benchmark-screen current|builtin|external]
/// [--benchmark-tag <name>]`
public struct BenchmarkOptions: Equatable, Sendable {
    /// What the run does. Only scrolling (then the panels and a resize) today.
    public enum Scenario: String, Sendable, Codable {
        case scroll
    }

    /// Which screen the window is moved to before measuring.
    public enum Screen: String, Sendable, Codable {
        case current, builtin, external
    }

    public static let flag = "--octopod-benchmark"
    static let sessionFlag = "--benchmark-session"
    static let secondsFlag = "--benchmark-seconds"
    static let screenFlag = "--benchmark-screen"
    static let tagFlag = "--benchmark-tag"
    static let secondsRange = 5...300
    public static let defaultSeconds = 20
    /// Session ids and tags: plain names that are safe in a file name and a log.
    static let maxNameBytes = 64

    public var scenario: Scenario
    /// The session to scroll; nil picks the longest conversation.
    public var sessionId: String?
    /// How long the conversation scrolls.
    public var seconds: Int
    public var screen: Screen
    /// Names the result file (`result-<tag>.json`); nil names it by the time.
    public var tag: String?

    public init(scenario: Scenario = .scroll, sessionId: String? = nil, seconds: Int = defaultSeconds, screen: Screen = .current, tag: String? = nil) {
        self.scenario = scenario
        self.sessionId = sessionId
        self.seconds = seconds
        self.screen = screen
        self.tag = tag
    }

    /// nil without the flag; otherwise the options, or what is wrong with them. Other
    /// arguments (AppKit's own) are ignored.
    public static func parse(_ arguments: [String]) -> Result<BenchmarkOptions, BenchmarkOptionsError>? {
        let words = Array(arguments.dropFirst())
        guard let start = words.firstIndex(of: flag) else { return nil }
        var options = BenchmarkOptions()
        guard let scenario = value(after: start, in: words).flatMap(Scenario.init(rawValue:)) else {
            return .failure(.invalid(flag))
        }
        options.scenario = scenario
        for (index, word) in words.enumerated() where word != flag && word.hasPrefix("--benchmark-") {
            let raw = value(after: index, in: words)
            switch word {
            case sessionFlag:
                guard let raw, isPlainName(raw) else { return .failure(.invalid(word)) }
                options.sessionId = raw
            case secondsFlag:
                guard let seconds = raw.flatMap(Int.init), secondsRange.contains(seconds) else { return .failure(.invalid(word)) }
                options.seconds = seconds
            case screenFlag:
                guard let screen = raw.flatMap(Screen.init(rawValue:)) else { return .failure(.invalid(word)) }
                options.screen = screen
            case tagFlag:
                guard let raw, isPlainName(raw) else { return .failure(.invalid(word)) }
                options.tag = raw
            default:
                return .failure(.unknown(word))
            }
        }
        return .success(options)
    }

    private static func value(after index: Int, in words: [String]) -> String? {
        words.indices.contains(index + 1) ? words[index + 1] : nil
    }

    /// 1 to 64 of A-Z, a-z, 0-9, `.`, `_` and `-`, not starting with `-` or `.`.
    static func isPlainName(_ name: String) -> Bool {
        guard (1...maxNameBytes).contains(name.utf8.count), let first = name.utf8.first,
              first != UInt8(ascii: "-"), first != UInt8(ascii: ".")
        else { return false }
        return name.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".")
        }
    }
}

public enum BenchmarkOptionsError: Error, Equatable, Sendable {
    /// The flag's value is missing or out of range.
    case invalid(String)
    /// A `--benchmark-…` flag that does not exist.
    case unknown(String)

    public var message: String {
        switch self {
        case .invalid(let flag): "\(flag) has a missing or invalid value"
        case .unknown(let flag): "\(flag) is not a benchmark option"
        }
    }
}
