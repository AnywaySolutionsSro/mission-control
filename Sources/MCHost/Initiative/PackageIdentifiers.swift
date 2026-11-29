import Foundation

/// A package name read from a package manager's output, which is untrusted (spec §17.1).
///
/// A name passes only if it matches
/// `^(@[a-z0-9][a-z0-9._-]{0,63}/)?[a-z0-9][a-z0-9+._@-]{0,127}$`, or, for a tapped Homebrew
/// formula or cask (`allowsTap`), one or two `owner/tap/` segments of `[a-z0-9._-]` before
/// such a name. Every part starts with a letter or digit, so a name that passes is never read
/// as an option (`-g`), a relative path (`../x`) or anything a shell would expand.
enum PackageName {
    /// The longest value worth matching; anything longer cannot pass the patterns.
    static let maxLength = 256

    static func parse(_ text: String, allowsTap: Bool = false) -> String? {
        guard isShortASCII(text) else { return nil }
        if text.wholeMatch(of: /(?:@[a-z0-9][a-z0-9._-]{0,63}\/)?[a-z0-9][a-z0-9+._@-]{0,127}/) != nil { return text }
        let tapped = /(?:[a-z0-9][a-z0-9._-]{0,63}\/){1,2}[a-z0-9][a-z0-9+._@-]{0,127}/
        return allowsTap && text.wholeMatch(of: tapped) != nil ? text : nil
    }
}

/// A package version read from a package manager's output, which is untrusted (spec §17.1):
/// `^[0-9A-Za-z][0-9A-Za-z+._~-]{0,63}$`. It never starts with `-` and holds no space, quote
/// or shell character.
enum PackageVersion {
    static func parse(_ text: String) -> String? {
        guard isShortASCII(text) else { return nil }
        return text.wholeMatch(of: /[0-9A-Za-z][0-9A-Za-z+._~-]{0,63}/) != nil ? text : nil
    }
}

/// Whether `text` is plain ASCII of at most `PackageName.maxLength` bytes. Checked before any
/// pattern, so a huge value is never matched and a look-alike character never passes.
private func isShortASCII(_ text: String) -> Bool {
    text.utf8.count <= PackageName.maxLength && text.utf8.allSatisfy { $0 < 0x80 }
}
