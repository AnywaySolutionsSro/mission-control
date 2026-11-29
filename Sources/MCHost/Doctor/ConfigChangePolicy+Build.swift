import Foundation
import MCProtocol

/// Building a change from what the model asked (`propose_config_change`): `files`, each a
/// `target`, an optional `path` that must name the target's own file, and either `edits`
/// (one to `maxEdits` exact `old`/`new` replacements, applied in order, each matching the
/// text exactly once) or `content` (a new file only).
extension ConfigChangePolicy {
    static func build(_ request: JSONValue, roots: AgentConfigRoots) throws(Refusal) -> [PlannedChange] {
        guard case .array(let files)? = request["files"], (1...maxFiles).contains(files.count) else {
            throw .invalid(["give one to four files"])
        }
        var changes: [PlannedChange] = []
        for (index, file) in files.enumerated() {
            let change = try plan(file, index: index, roots: roots)
            guard !changes.contains(where: { $0.path == change.path }) else { throw .invalid(["a file is named twice"]) }
            changes.append(change)
        }
        guard changes.reduce(0, { $0 + $1.wire.diff.utf8.count }) <= maxDiffBytes else { throw .tooLarge }
        return changes
    }

    private static func plan(_ file: JSONValue, index: Int, roots: AgentConfigRoots) throws(Refusal) -> PlannedChange {
        guard let name = file["target"]?.stringValue else { throw .invalid(["file \(index) has no target"]) }
        guard let target = WritableTarget(rawValue: name) else { throw .notAllowed(WritableTarget.shownName(of: name)) }
        let path: String?
        switch file["path"] {
        case nil, .null?: path = nil
        case .string(let value)?: path = value
        default: throw .invalid(["file \(index) has a path that is not text"])
        }
        let place = try place(target, path: path, roots: roots)
        let current = ConfigWriter.readRegular(place.path, maxBytes: maxBytes)
        if place.exists, current == nil { throw .tooLarge }
        let old = try current.map { (read) throws(Refusal) -> String in
            guard let text = String(data: read.data, encoding: .utf8) else { throw .invalid(["the file is not UTF-8 text"]) }
            return text
        }
        let new = try result(file, old: old, index: index)
        try check(target, old: old, new: new)
        let display = roots.tilde(place.path)
        let diff = UnifiedDiff.render(old: old ?? "", new: new, path: display, shown: ConfigChangeLines.shown(target, old: old ?? ""))
        let wire = ConfigFileChange(
            target: target.rawValue, displayPath: display, isNew: !place.exists, executable: false, diff: diff,
            baseSHA256: ConfigWriter.sha256(current?.data), newSHA256: ConfigWriter.sha256(Data(new.utf8)) ?? "")
        return PlannedChange(path: place.path, old: current?.data, new: Data(new.utf8), mode: current?.mode ?? 0o644, wire: wire)
    }

    /// The file's new text: its edits applied, or its content when it is new.
    private static func result(_ file: JSONValue, old: String?, index: Int) throws(Refusal) -> String {
        switch (file["edits"], file["content"]) {
        case (.array(let edits)?, nil):
            return try edited(old, edits: edits)
        case (nil, .string(let content)?) where old == nil:
            return content
        case (nil, .string?):
            throw .invalid(["file \(index): content makes a new file only; change an existing one with edits"])
        default:
            throw .invalid(["file \(index) needs either edits or content"])
        }
    }

    /// `text` with each edit applied in turn; each `old` must occur exactly once in the text
    /// as the edits before it left it. Matched byte for byte.
    static func edited(_ text: String?, edits: [JSONValue]) throws(Refusal) -> String {
        guard (1...maxEdits).contains(edits.count) else { throw .invalid(["give one to eight edits"]) }
        guard let text else { throw .editNotFound(0) }
        var bytes = Array(text.utf8)
        for (index, edit) in edits.enumerated() {
            guard let old = edit["old"]?.stringValue, let new = edit["new"]?.stringValue, !old.isEmpty else {
                throw .invalid(["edit \(index) needs a non-empty old text and a new text"])
            }
            guard old.utf8.count <= maxBytes, new.utf8.count <= maxBytes else { throw .tooLarge }
            let needle = Array(old.utf8)
            let found = occurrences(of: needle, in: bytes, limit: 2)
            guard let start = found.first else { throw .editNotFound(index) }
            guard found.count == 1 else { throw .editAmbiguous(index) }
            bytes.replaceSubrange(start..<(start + needle.count), with: Array(new.utf8))
            guard bytes.count <= maxBytes else { throw .tooLarge }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Where `needle` starts in `haystack`, at most `limit` places (Knuth–Morris–Pratt, so
    /// a long repetitive text costs no more than its length).
    static func occurrences(of needle: [UInt8], in haystack: [UInt8], limit: Int) -> [Int] {
        var failure = [Int](repeating: 0, count: needle.count)
        var length = 0
        for index in needle.indices.dropFirst() {
            while length > 0, needle[index] != needle[length] { length = failure[length - 1] }
            if needle[index] == needle[length] { length += 1 }
            failure[index] = length
        }
        var found: [Int] = []
        var matched = 0
        for (index, byte) in haystack.enumerated() {
            while matched > 0, byte != needle[matched] { matched = failure[matched - 1] }
            if byte == needle[matched] { matched += 1 }
            if matched == needle.count {
                found.append(index + 1 - needle.count)
                guard found.count < limit else { break }
                matched = failure[matched - 1]
            }
        }
        return found
    }
}
