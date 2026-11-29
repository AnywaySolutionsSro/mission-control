import Foundation
import MCProtocol

/// One idea as the model proposed it, validated and cleaned.
struct IdeaDraft: Equatable, Sendable {
    let kind: SupervisorIdea.Kind
    let title: String
    let rationale: String
    let proposedPrompt: String?
    let businessLogic: Bool
}

/// The structured answer of an ideas run: the input schema of the `submit_ideas` tool the model
/// must call, and a validation that is tolerant of shape and strict on content.
enum IdeaSchema {
    static let maxIdeas = 3
    static let maxTitleCharacters = 120
    static let maxRationaleBytes = 4096
    static let maxPromptBytes = 4096
    static let fields: Set<String> = ["kind", "title", "rationale", "proposedPrompt", "businessLogic"]

    static let json = """
        {"type":"object","additionalProperties":false,"required":["ideas"],"properties":{"ideas":{"type":"array",\
        "maxItems":3,"items":{"type":"object","additionalProperties":false,\
        "required":["kind","title","rationale","proposedPrompt","businessLogic"],"properties":{\
        "kind":{"type":"string","enum":["idea","recommendation","opinion","question"]},\
        "title":{"type":"string","minLength":1,"maxLength":120},\
        "rationale":{"type":"string","minLength":1,"maxLength":4096},\
        "proposedPrompt":{"type":["string","null"],"maxLength":4096},\
        "businessLogic":{"type":"boolean"}}}}}}
        """

    struct Invalid: Error, Equatable {
        let reason: String
    }

    /// The input of a `submit_ideas` call. Tolerant of the shape models actually send (extra
    /// fields, the list as a JSON string or a bare array, missing optional fields, over-long
    /// text) and strict on content: every string is cleaned and bounded, unusable items are
    /// dropped, at most `limit` (by default `maxIdeas`) are kept. Fails only when nothing
    /// usable came back.
    static func validate(_ value: JSONValue, limit: Int = maxIdeas) throws(Invalid) -> [IdeaDraft] {
        guard let items = ideaItems(value) else {
            throw Invalid(reason: "no \"ideas\" list in the answer")
        }
        let drafts = items.compactMap(draft)
        if drafts.isEmpty, !items.isEmpty {
            throw Invalid(reason: "none of the \(items.count) ideas had a title and a rationale")
        }
        return Array(drafts.prefix(max(0, limit)))
    }

    /// The list of ideas wherever the model put it: `{"ideas": [...]}`, `{"ideas": "[...]"}`
    /// (a JSON string) or a bare array.
    private static func ideaItems(_ value: JSONValue) -> [JSONValue]? {
        switch value {
        case .array(let items):
            return items
        case .object(let root):
            switch root["ideas"] {
            case .array(let items)?:
                return items
            case .string(let text)? where text.utf8.count <= 64 * 1024:
                guard let data = text.data(using: .utf8),
                      case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: data)
                else { return nil }
                return items
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// One idea, or nil when it has no usable title or rationale.
    private static func draft(_ item: JSONValue) -> IdeaDraft? {
        guard case .object(let members) = item else { return nil }
        let kind = members["kind"]?.stringValue.flatMap(SupervisorIdea.Kind.init(rawValue:)) ?? .idea
        guard let rawTitle = members["title"]?.stringValue else { return nil }
        let firstLine = rawTitle.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let title = String(SupervisorText.line(firstLine, maxBytes: maxTitleCharacters * 4).prefix(maxTitleCharacters))
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let rawRationale = members["rationale"]?.stringValue else { return nil }
        let rationale = SupervisorText.clean(rawRationale, maxBytes: maxRationaleBytes)
        guard !rationale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let prompt = members["proposedPrompt"]?.stringValue.map { SupervisorText.clean($0, maxBytes: maxPromptBytes) }
        let cleanedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? prompt : nil
        let businessLogic: Bool
        if case .bool(let flag)? = members["businessLogic"] { businessLogic = flag } else { businessLogic = false }
        return IdeaDraft(
            kind: kind, title: title, rationale: rationale, proposedPrompt: cleanedPrompt, businessLogic: businessLogic)
    }

    /// The key two ideas are the same by: the title, case- and punctuation-insensitive.
    static func dedupeKey(_ title: String) -> String {
        let key = title.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
        return key.isEmpty ? title.lowercased() : key
    }
}
