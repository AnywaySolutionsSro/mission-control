import Foundation
import MCProtocol

/// The mentions a draft holds: what the user accepted from the `@` picker, plus the images
/// attached to it when it goes. A mention is sent only while its text (`@path`, `@agent`,
/// `$skill`) is still in the draft as a word of its own, so deleting the text drops it.
public enum DraftMentions {
    /// The most mentions one draft keeps; accepting more replaces none and adds none.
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

    /// The images among `attachments` the host stored inside `folder` (the session's), as
    /// image mentions of their path relative to it. The drivers read an image mention only
    /// there and refuse the whole message otherwise, so an image stored anywhere else is no
    /// mention: its host path still goes in the text (`AttachmentPrompt`), as before.
    public static func images(from attachments: [ComposerAttachment], in folder: String) -> [Mention] {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return attachments.compactMap { attachment in
            guard attachment.kind == .image, let path = attachment.hostPath, prefix.count > 1, path.hasPrefix(prefix)
            else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            // Contained, with nothing hidden, and a file rather than a folder.
            guard MentionPicker.isAcceptable(Mention(kind: .file, name: "", path: relative)), !relative.hasSuffix("/")
            else { return nil }
            return Mention(kind: .image, name: CardText.plain(attachment.name, maxLength: 128), path: relative)
        }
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

    private static func isWord(_ range: NSRange, in text: NSString) -> Bool {
        let blank = CharacterSet.whitespacesAndNewlines
        let before = range.location == 0 || isBlank(text.character(at: range.location - 1), blank)
        let end = range.location + range.length
        return before && (end == text.length || isBlank(text.character(at: end), blank))
    }

    private static func isBlank(_ unit: unichar, _ blank: CharacterSet) -> Bool {
        Unicode.Scalar(unit).map(blank.contains) ?? false
    }
}
