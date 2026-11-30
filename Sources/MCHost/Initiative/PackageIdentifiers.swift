import Foundation
import Synchronization

/// A package name read from a package manager's output, which is untrusted (spec §17.1).
///
/// A name passes only if it matches
/// `^(@[a-z0-9][a-z0-9._-]{0,63}/)?[a-z0-9][a-z0-9+._@-]{0,127}$`, or, for a tapped Homebrew
/// formula or cask (`allowsTap`), one or two `owner/tap/` segments of `[a-z0-9._-]` before
/// such a name. Every part starts with a letter or digit, so a name that passes is never read
/// as an option (`-g`), a relative path (`../x`) or anything a shell would expand.
///
/// The patterns are scans over the bytes, built once: nothing is compiled per entry, and a
/// value longer than any match is rejected before it is split.
enum PackageName {
    /// Which manager a name comes from; each narrows the shared pattern (`parse(_:for:)`).
    enum Manager: Sendable {
        /// No `@scope/`; one or two tap segments allowed.
        case brew
        /// npm and pnpm: an optional `@scope/`, then a name with no `@` or `+`.
        case node
        /// `[a-z0-9][a-z0-9._-]*`, after ASCII folding.
        case pip
    }

    /// The longest value that could pass: two tap segments of 64 and a name of 128.
    static let maxLength = 64 + 1 + 64 + 1 + 128

    static func parse(_ text: String, allowsTap: Bool = false) -> String? {
        guard text.utf8.count <= maxLength else { return nil }
        let parts = text.utf8.split(separator: slash, omittingEmptySubsequences: false)
        let name = BytePattern.name.matches(parts[parts.count - 1])
        let plain = parts.count == 1
            || parts.count == 2 && parts[0].first == at && BytePattern.scope.matches(parts[0].dropFirst())
        let tapped = allowsTap && parts.count <= 3 && parts.dropLast().allSatisfy { BytePattern.scope.matches($0) }
        return name && (plain || tapped) ? text : nil
    }

    /// The shared pattern, narrowed for `manager` (a controller ruling on top of spec §17.1).
    static func parse(_ text: String, for manager: Manager) -> String? {
        switch manager {
        case .brew:
            return text.utf8.first == at ? nil : parse(text, allowsTap: true)
        case .node:
            let base = text.utf8.split(separator: slash).last ?? Substring(text).utf8
            return base.contains(at) || base.contains(plus) ? nil : parse(text)
        case .pip:
            return BytePattern.pip.matches(text.utf8) ? parse(text) : nil
        }
    }

    private static let slash = UInt8(ascii: "/")
    private static let at = UInt8(ascii: "@")
    private static let plus = UInt8(ascii: "+")
}

/// A package version read from a package manager's output, which is untrusted (spec §17.1):
/// `^[0-9A-Za-z][0-9A-Za-z+._~-]{0,63}$`. It never starts with `-` and holds no space, quote
/// or shell character. A Homebrew cask's version may also hold `,` (`allowsComma`), as in
/// `4.30.0,149282`: it is only shown, never placed in a command.
enum PackageVersion {
    static func parse(_ text: String, allowsComma: Bool = false) -> String? {
        (allowsComma ? BytePattern.caskVersion : BytePattern.version).matches(text.utf8) ? text : nil
    }
}

/// The work the patterns do, for the test that bounds what hostile entries cost: the bytes
/// each match inspects are added to `counter`. Nil, and nothing counted, everywhere else.
enum ByteScan {
    @TaskLocal static var counter: ByteScanCounter?
}

/// A running total of inspected bytes.
final class ByteScanCounter: Sendable {
    private let total = Mutex(0)

    var value: Int { total.withLock { $0 } }

    func add(_ bytes: Int) { total.withLock { $0 += bytes } }
}

/// One pattern of the form `[first][rest]{0,maxLength-1}` over bytes.
private struct BytePattern: Sendable {
    let first: Set<UInt8>
    let rest: Set<UInt8>
    let maxLength: Int

    init(first: String, rest: String, maxLength: Int) {
        self.first = Set(first.utf8)
        self.rest = Set(rest.utf8)
        self.maxLength = maxLength
    }

    func matches<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8 {
        guard let head = bytes.first, first.contains(head), bytes.count <= maxLength else { return false }
        var inspected = 1
        defer { ByteScan.counter?.add(inspected) }
        return bytes.dropFirst().allSatisfy { inspected += 1; return rest.contains($0) }
    }

    private static let lower = "abcdefghijklmnopqrstuvwxyz0123456789"
    private static let alnum = lower + "ABCDEFGHIJKLMNOPQRSTUVWXYZ"

    static let name = BytePattern(first: lower, rest: lower + "+._@-", maxLength: 128)
    static let scope = BytePattern(first: lower, rest: lower + "._-", maxLength: 64)
    static let pip = BytePattern(first: lower, rest: lower + "._-", maxLength: 128)
    static let version = BytePattern(first: alnum, rest: alnum + "+._~-", maxLength: 64)
    static let caskVersion = BytePattern(first: alnum, rest: alnum + "+._~,-", maxLength: 64)
}
