import Foundation
import MCCore
import MCProtocol

/// Reads the JSON Schema of an MCP elicitation into a form this app can show in full, and
/// checks a filled-in form against it before it goes back.
///
/// The schema is the server's: untrusted. Only a flat object of at most `maxFields` text,
/// number, boolean and choice properties is a form. Anything this cannot show exactly as the
/// answer will be sent (a nested object, an array, a keyword that narrows the value, a name
/// or choice with hidden characters) is not, and the request is then declined, never accepted.
public enum FormSchema {
    public static let maxFields = 12
    public static let maxChoices = 50
    public static let maxMessage = 1_000
    /// A field's label and each of its choices.
    public static let maxLabel = 120
    public static let maxKey = 64
    public static let maxURL = 2_048
    /// The longest text the user may send in one field.
    public static let maxText = 10_000

    /// Keywords that change which values a property accepts in ways the form cannot show.
    static let unsupportedKeywords = ["oneOf", "anyOf", "allOf", "not", "const", "$ref", "items", "properties"]
    static let webSchemes: Set<String> = ["http", "https"]

    /// The form for `schema` and the page `url`, or `nil` when either cannot be shown in
    /// full. No schema is a form without fields. Fields come in key order.
    public static func prompt(message: String, schema: JSONValue?, url: String?) -> FormPrompt? {
        guard let fields = fields(of: schema) else { return nil }
        if let url, !isWebAddress(url) { return nil }
        return FormPrompt(message: TextSanitizer.plain(message, maxLength: maxMessage), fields: fields, url: url)
    }

    // MARK: Fields

    private static func fields(of schema: JSONValue?) -> [FormField]? {
        guard let schema else { return [] }
        guard case .object(let members) = schema, members["type"] == .string("object") else { return nil }
        var properties: [String: JSONValue] = [:]
        if let raw = members["properties"] {
            guard case .object(let listed) = raw else { return nil }
            properties = listed
        }
        guard properties.count <= maxFields, let required = required(members["required"], among: properties) else { return nil }
        var fields: [FormField] = []
        for key in properties.keys.sorted() {
            guard isPlain(key, maxLength: maxKey), let property = properties[key], let kind = kind(of: property) else { return nil }
            let title = property["title"]?.stringValue.map { TextSanitizer.plain($0, maxLength: maxLabel) } ?? ""
            fields.append(FormField(key: key, label: title.isEmpty ? key : title, kind: kind, required: required.contains(key)))
        }
        return fields
    }

    /// The required names, or `nil` when the list is not names of these properties.
    private static func required(_ raw: JSONValue?, among properties: [String: JSONValue]) -> Set<String>? {
        guard let raw else { return [] }
        guard case .array(let list) = raw else { return nil }
        var names: Set<String> = []
        for entry in list {
            guard let name = entry.stringValue, properties[name] != nil else { return nil }
            names.insert(name)
        }
        return names
    }

    private static func kind(of property: JSONValue) -> FormField.Kind? {
        guard case .object(let members) = property, unsupportedKeywords.allSatisfy({ members[$0] == nil }) else { return nil }
        let type = members["type"]
        if let choices = members["enum"] {
            guard type == nil || type == .string("string") else { return nil }
            return choice(choices)
        }
        switch type {
        case .string("string"): return .text
        case .string("number"), .string("integer"): return .number
        case .string("boolean"): return .boolean
        default: return nil
        }
    }

    /// A short list of distinct strings, each shown exactly as it is sent.
    private static func choice(_ raw: JSONValue) -> FormField.Kind? {
        guard case .array(let list) = raw, !list.isEmpty, list.count <= maxChoices else { return nil }
        var choices: [String] = []
        for entry in list {
            guard let text = entry.stringValue, isPlain(text, maxLength: maxLabel), !choices.contains(text) else { return nil }
            choices.append(text)
        }
        return .choice(choices)
    }

    /// Not empty, and unchanged by cleaning: what the user reads is what is sent.
    private static func isPlain(_ text: String, maxLength: Int) -> Bool {
        !text.isEmpty && text.count <= maxLength && TextSanitizer.plain(text, maxLength: maxLength) == text
    }

    /// An `http` or `https` address with a host and no user part (`https://bank@evil` reads
    /// as the bank), short and free of hidden characters.
    private static func isWebAddress(_ url: String) -> Bool {
        guard isPlain(url, maxLength: maxURL), !url.contains(" "), let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), webSchemes.contains(scheme),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil
        else { return false }
        return true
    }

    // MARK: The answer

    /// False for a form with a field of a kind this version cannot show (`FormField.Kind.unknown`,
    /// which `prompt` never makes): such a form can only be declined.
    public static func isShownInFull(_ prompt: FormPrompt) -> Bool {
        !prompt.fields.contains { $0.kind == .unknown }
    }

    /// `values` when they fit `prompt`'s fields: no name the form did not show, every
    /// required field present (a required text not empty), every value of its field's kind.
    /// `nil` otherwise, and for a form not shown in full: then nothing is accepted. No values
    /// fit a form without fields.
    public static func validated(_ values: [String: JSONValue]?, for prompt: FormPrompt) -> [String: JSONValue]? {
        let values = values ?? [:]
        let known = Set(prompt.fields.map(\.key))
        guard isShownInFull(prompt), values.keys.allSatisfy(known.contains) else { return nil }
        for field in prompt.fields {
            guard let value = values[field.key] else {
                if field.required { return nil }
                continue
            }
            guard fits(value, field) else { return nil }
        }
        return values
    }

    private static func fits(_ value: JSONValue, _ field: FormField) -> Bool {
        switch (field.kind, value) {
        case (.text, .string(let text)): text.count <= maxText && !(field.required && text.isEmpty)
        case (.number, .number(let number)): number.isFinite
        case (.boolean, .bool): true
        case (.choice(let choices), .string(let text)): choices.contains(text)
        default: false
        }
    }

    // MARK: Text

    /// The form as plain lines, for places that show text only (the card detail of an older
    /// client): the message, the page, then each field with its kind.
    public static func plainText(_ prompt: FormPrompt) -> String {
        var lines = prompt.message.isEmpty ? [] : [prompt.message]
        if let url = prompt.url { lines.append("Open: " + url) }
        for field in prompt.fields {
            let kind = switch field.kind {
            case .text: "text"
            case .number: "number"
            case .boolean: "yes or no"
            case .choice(let choices): "one of: " + choices.joined(separator: ", ")
            case .unknown: "not supported"
            }
            lines.append(field.label + " (" + kind + (field.required ? ", required" : "") + ")")
        }
        return lines.joined(separator: "\n")
    }
}
