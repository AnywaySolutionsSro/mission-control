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
/// must call, and its strict validation: any deviation rejects the whole answer.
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

    /// The input of a `submit_ideas` call, checked against the schema by hand.
    static func validate(_ value: JSONValue) throws(Invalid) -> [IdeaDraft] {
        guard case .object(let root) = value, Set(root.keys) == ["ideas"], case .array(let items)? = root["ideas"] else {
            throw Invalid(reason: "expected an object with only \"ideas\"")
        }
        guard items.count <= maxIdeas else { throw Invalid(reason: "more than \(maxIdeas) ideas") }
        return try items.map { item throws(Invalid) in try draft(item) }
    }

    private static func draft(_ item: JSONValue) throws(Invalid) -> IdeaDraft {
        guard case .object(let members) = item, Set(members.keys) == fields else {
            throw Invalid(reason: "an idea must have exactly \(fields.sorted().joined(separator: ", "))")
        }
        guard let kind = members["kind"]?.stringValue.flatMap(SupervisorIdea.Kind.init(rawValue:)) else {
            throw Invalid(reason: "unknown kind")
        }
        guard let rawTitle = members["title"]?.stringValue, rawTitle.count <= maxTitleCharacters,
              !rawTitle.contains(where: \.isNewline)
        else { throw Invalid(reason: "title must be one line of at most \(maxTitleCharacters) characters") }
        let title = SupervisorText.line(rawTitle, maxBytes: maxTitleCharacters * 4)
        guard !title.isEmpty else { throw Invalid(reason: "empty title") }
        guard let rawRationale = members["rationale"]?.stringValue, rawRationale.utf8.count <= maxRationaleBytes else {
            throw Invalid(reason: "rationale must be a string of at most \(maxRationaleBytes) bytes")
        }
        let rationale = SupervisorText.clean(rawRationale, maxBytes: maxRationaleBytes)
        guard !rationale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Invalid(reason: "empty rationale")
        }
        let prompt = try proposedPrompt(members["proposedPrompt"])
        guard case .bool(let businessLogic)? = members["businessLogic"] else {
            throw Invalid(reason: "businessLogic must be a boolean")
        }
        return IdeaDraft(
            kind: kind, title: title, rationale: rationale, proposedPrompt: prompt, businessLogic: businessLogic)
    }

    private static func proposedPrompt(_ value: JSONValue?) throws(Invalid) -> String? {
        switch value {
        case .null?:
            return nil
        case .string(let raw)? where raw.utf8.count <= maxPromptBytes:
            let cleaned = SupervisorText.clean(raw, maxBytes: maxPromptBytes)
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cleaned
        default:
            throw Invalid(reason: "proposedPrompt must be null or a string of at most \(maxPromptBytes) bytes")
        }
    }

    /// The key two ideas are the same by: the title, case- and punctuation-insensitive.
    static func dedupeKey(_ title: String) -> String {
        let key = title.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
        return key.isEmpty ? title.lowercased() : key
    }
}
