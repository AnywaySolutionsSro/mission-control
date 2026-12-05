import Foundation
import MCProtocol

/// The mentions a draft holds: what the user accepted from the `@` picker, plus the images
/// attached to it when it goes. A mention is sent only while its text (`@path`, `@agent`,
/// `$skill`) is still in the draft as a word of its own: after the start or whitespace, and
/// before the end, whitespace or closing punctuation (`@a.swift,` counts). Deleting or
/// changing the text drops it.
public enum DraftMentions {
    /// The most mentions one draft keeps; accepting more replaces none and adds none (the
    /// caller first drops those no longer in the text, `present`).
    public static let limit = 64

    /// `list` with `mention` added once, at the end.
    static func adding(_ mention: Mention, to list: [Mention]) -> [Mention] {
        guard !list.contains(mention), list.count < limit else { return list }
        return list + [mention]
    }

    /// The mentions of `list` whose text is still in `text`, in their order.
    public static func present(_ list: [Mention], in text: String) -> [Mention] {
        let nsText = text as NSString
        return list.filter { !ranges(of: MentionPicker.insertion(for: $0), in: nsText, first: true).isEmpty }
    }

    /// Where the mentions' texts stand in `text` as words of their own (start or whitespace
    /// before, end or whitespace after), as UTF-16 ranges: what the composer draws as chips.
    public static func ranges(of list: [Mention], in text: String) -> [NSRange] {
        let nsText = text as NSString
        var seen: Set<String> = []
        return list.map(MentionPicker.insertion(for:)).filter { seen.insert($0).inserted }.flatMap {
            ranges(of: $0, in: nsText, first: false)
        }
    }

    /// The images among `attachments` as image mentions: one the host stored inside `folder`
    /// (the session's) by its path relative to it, one stored in the host's upload folder for
    /// session `sessionId` (`…/attachments/<sessionId>/<name>`) by its absolute path. The
    /// drivers read an image mention only from those two places and refuse the whole message
    /// otherwise, so an image stored anywhere else is no mention: its host path still goes in
    /// the text (`AttachmentPrompt`), as before.
    public static func images(from attachments: [ComposerAttachment], in folder: String, sessionId: String? = nil) -> [Mention] {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return attachments.compactMap { attachment in
            guard attachment.kind == .image, let path = attachment.hostPath else { return nil }
            let name = CardText.plain(attachment.name, maxLength: 128)
            if let sessionId, isUpload(path, of: sessionId) { return Mention(kind: .image, name: name, path: path) }
            guard prefix.count > 1, path.hasPrefix(prefix) else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            // Contained, with nothing hidden, and a file rather than a folder.
            guard MentionPicker.isAcceptable(Mention(kind: .file, name: "", path: relative)), !relative.hasSuffix("/")
            else { return nil }
            return Mention(kind: .image, name: name, path: relative)
        }
    }

    /// The upload folder's name on the host, beside the session folders.
    static let uploadsFolder = "attachments"

    /// True when `path` is a file directly in the host's upload folder of `sessionId`.
    static func isUpload(_ path: String, of sessionId: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), parts.count >= 4, !sessionId.isEmpty else { return false }
        let name = String(parts[parts.count - 1])
        return parts[parts.count - 2] == sessionId && parts[parts.count - 3] == uploadsFolder
            && MentionPicker.isAcceptable(Mention(kind: .file, name: "", path: name)) && !parts.contains("..")
    }

    private static func ranges(of token: String, in text: NSString, first: Bool) -> [NSRange] {
        var found: [NSRange] = []
        var searched = NSRange(location: 0, length: text.length)
        while searched.length > 0 {
            let range = text.range(of: token, options: .literal, range: searched)
            guard range.location != NSNotFound else { break }
            if isWord(range, in: text) {
                found.append(range)
                if first { break }
            }
            let next = range.location + 1
            searched = NSRange(location: next, length: text.length - next)
        }
        return found
    }

    /// What may follow a mention's text: whitespace, or punctuation that ends a sentence or
    /// a bracket (not `/`, `.`-then-letters or `-`, which would make it another name).
    private static let after = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:!?)]}\"'"))

    private static func isWord(_ range: NSRange, in text: NSString) -> Bool {
        let before = range.location == 0 || isIn(text.character(at: range.location - 1), .whitespacesAndNewlines)
        let end = range.location + range.length
        guard before, end < text.length else { return before }
        let next = text.character(at: end)
        // A full stop ends a sentence only when nothing but whitespace or the end follows it.
        if next == 0x2E {
            return end + 1 == text.length || isIn(text.character(at: end + 1), .whitespacesAndNewlines)
        }
        return isIn(next, after)
    }

    private static func isIn(_ unit: unichar, _ set: CharacterSet) -> Bool {
        Unicode.Scalar(unit).map(set.contains) ?? false
    }
}
