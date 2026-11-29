import Foundation
import MCProtocol

/// Bounds and cleans the strings app-server sends before they become timeline rows, notices
/// or parts of an approval. Every function returns text within its stated limit, whatever
/// the input, and reads no more of a huge input than it keeps.
enum CodexShown {
    static let summaryLength = 200
    static let nameLength = 64
    static let pathLength = 1_024
    static let detailBytes = 4 << 10
    static let userBytes = 16 << 10
    static let assistantBytes = 256 << 10

    /// Input read per byte of output (`block`, `tail`) or per Character (`line`): room for
    /// escape sequences and hidden scalars.
    private static let inputPerOutputByte = 2
    private static let inputPerLineCharacter = 16
    private static let maxIndent = 64
    private static let ellipsis = "…"
    private static let quote = UInt8(ascii: "'")
    /// The wrappers Codex runs a command in: `<shell> -lc '<command>'`.
    private static let shellPrefixes = ["/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh"].flatMap { shell in
        ["-lc", "-c"].map { "\(shell) \($0) '" }
    }

    // MARK: Text

    /// The first non-empty line of `text` as one plain line of at most `maxLength` Characters.
    static func line(_ text: String, maxLength: Int = summaryLength) -> String {
        let source = head(text, maxBytes: maxLength * inputPerLineCharacter)
        let first = source.split(maxSplits: 1, whereSeparator: \.isNewline).first ?? ""
        return TextSanitizer.plain(String(first), maxLength: maxLength)
    }

    /// The start of a multi-line text: escape sequences and hidden scalars removed, leading
    /// indentation kept, at most `maxBytes` UTF-8 bytes, ending in `…` when cut.
    static func block(_ text: String, maxBytes: Int) -> String {
        let source = head(text, maxBytes: maxBytes * inputPerOutputByte)
        let output = cleaned(source, lineLength: maxBytes, stopAfter: maxBytes)
        guard source.utf8.count < text.utf8.count || output.utf8.count > maxBytes else { return output }
        return head(output, maxBytes: maxBytes - ellipsis.utf8.count) + ellipsis
    }

    /// The end of a multi-line text (a command's output), cleaned like `block`, at most
    /// `maxBytes` UTF-8 bytes, starting with `…` when cut.
    static func tail(_ text: String, maxBytes: Int) -> String {
        let source = end(text, maxBytes: maxBytes * inputPerOutputByte)
        // No line is cut here: the end of the last one is what must survive.
        let output = cleaned(source, lineLength: maxBytes * inputPerOutputByte, stopAfter: .max)
        guard source.utf8.count < text.utf8.count || output.utf8.count > maxBytes else { return output }
        return ellipsis + end(output, maxBytes: maxBytes - ellipsis.utf8.count)
    }

    /// `text`, or `nil` when nothing in it is visible.
    static func nonBlank(_ text: String) -> String? {
        text.allSatisfy(\.isWhitespace) ? nil : text
    }

    /// True when `text` is not empty, has no hidden character and fits `maxLength`: it is
    /// shown exactly as it was sent.
    static func isClean(_ text: String, maxLength: Int) -> Bool {
        let shown = TextSanitizer.reveal(text, maxLength: maxLength)
        return !text.isEmpty && !shown.hadHiddenCharacters && !shown.truncated
    }

    /// The longest prefix of whole scalars within `maxBytes` UTF-8 bytes. Cutting by bytes,
    /// not Characters, keeps the cost flat even for one huge grapheme cluster.
    static func head(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var cut = text.utf8.index(text.startIndex, offsetBy: maxBytes)
        while String.Index(cut, within: text.unicodeScalars) == nil {
            cut = text.utf8.index(before: cut)
        }
        return String(text[..<cut])
    }

    /// The longest suffix of whole scalars within `maxBytes` UTF-8 bytes.
    static func end(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var cut = text.utf8.index(text.endIndex, offsetBy: -maxBytes)
        while String.Index(cut, within: text.unicodeScalars) == nil {
            cut = text.utf8.index(after: cut)
        }
        return String(text[cut...])
    }

    private static func cleaned(_ source: String, lineLength: Int, stopAfter maxBytes: Int) -> String {
        var output = ""
        for (index, raw) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            if output.utf8.count > maxBytes { break }
            if index > 0 { output += "\n" }
            let text = TextSanitizer.plain(String(raw), maxLength: lineLength)
            if !text.isEmpty {
                output += String(raw.prefix { $0 == " " || $0 == "\t" }.prefix(maxIndent)) + text
            }
        }
        return output
    }

    // MARK: Commands, JSON and counts

    /// The command inside Codex's shell wrapper: `/bin/zsh -lc 'touch b.txt'` is `touch b.txt`.
    /// Only a single-quoted command without a quote in it is unwrapped, because the shell
    /// runs exactly those characters. Anything else is returned whole, so what is shown, and
    /// what the rules read, is never less than what runs.
    static func command(_ raw: String) -> String {
        let bytes = raw.utf8
        for prefix in shellPrefixes where bytes.starts(with: prefix.utf8) && bytes.last == quote {
            let inner = bytes.dropFirst(prefix.utf8.count).dropLast()
            if !inner.contains(quote), inner.contains(where: { $0 > UInt8(ascii: " ") }) {
                return String(decoding: inner, as: UTF8.self)
            }
        }
        return raw
    }

    /// `value` as compact JSON with sorted keys.
    static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Lines in `text`; a last line without a newline counts too.
    static func lineCount(_ text: String) -> Int {
        guard let last = text.utf8.last else { return 0 }
        let newlines = text.utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        return last == UInt8(ascii: "\n") ? newlines : newlines + 1
    }
}

/// Values by key, at most `limit`: past it the oldest entry is forgotten and handed back.
/// Every operation costs the same however many entries there are, so a stream of new ids
/// never slows the mapper down.
struct CodexRecentTable<Value: Sendable>: Sendable {
    private struct Slot: Sendable {
        let stamp: Int
        var value: Value
    }

    private struct Place: Sendable {
        let key: String
        let stamp: Int
    }

    let limit: Int
    private var slots: [String: Slot] = [:]
    /// Keys in insertion order from `head` on. A removed key stays until it is passed over.
    private var queue: [Place] = []
    private var head = 0
    private var stamps = 0

    init(limit: Int) {
        self.limit = limit
    }

    var count: Int { slots.count }

    /// Every entry, oldest first.
    var entries: [(key: String, value: Value)] {
        queue[head...].compactMap { place in
            slots[place.key].flatMap { $0.stamp == place.stamp ? (place.key, $0.value) : nil }
        }
    }

    func value(_ key: String) -> Value? {
        slots[key]?.value
    }

    /// Stores `value`; a new key goes last. Returns the entry forgotten to make room.
    @discardableResult
    mutating func set(_ key: String, _ value: Value) -> (key: String, value: Value)? {
        if let slot = slots[key] {
            slots[key] = Slot(stamp: slot.stamp, value: value)
            return nil
        }
        stamps += 1
        slots[key] = Slot(stamp: stamps, value: value)
        queue.append(Place(key: key, stamp: stamps))
        var forgotten: (key: String, value: Value)?
        while slots.count > limit, forgotten == nil {
            let place = queue[head]
            head += 1
            if let slot = slots[place.key], slot.stamp == place.stamp {
                slots[place.key] = nil
                forgotten = (place.key, slot.value)
            }
        }
        if queue.count > 2 * limit + 8 {
            queue = queue[head...].filter { slots[$0.key]?.stamp == $0.stamp }
            head = 0
        }
        return forgotten
    }

    /// Changes the value of `key` in place, without copying what it holds. Nothing happens
    /// when the key is not there.
    mutating func update(_ key: String, _ change: (inout Value) -> Void) {
        guard var slot = slots.removeValue(forKey: key) else { return }
        change(&slot.value)
        slots[key] = slot
    }

    @discardableResult
    mutating func remove(_ key: String) -> Value? {
        slots.removeValue(forKey: key)?.value
    }

    mutating func removeAll() {
        slots = [:]
        queue = []
        head = 0
    }
}
