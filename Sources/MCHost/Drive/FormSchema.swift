import Foundation
import MCCore
import MCProtocol

/// Reads the JSON Schema of an MCP elicitation into a form this app can show in full, and
/// checks a filled-in form against it before it goes back.
///
/// The schema is the server's: untrusted. Only a flat object of at most `maxFields` text,
/// number, boolean and choice properties is a form. A schema whose shape this cannot show (a
/// nested object, an array, a combinator such as `oneOf`, extra properties, a name or choice
/// with hidden characters) is not, and the request is then declined, never accepted.
///
/// What is sent back is always exactly what the user typed or picked under the names shown.
/// Limits a property puts on a value that the form does not show (`format`, `minimum`,
/// `maximum`, `minLength`, `maxLength`) are accepted and left to the server to enforce.
/// A `title` too long to show whole makes it not a form, as a label must say all the server
/// said. Two keywords the form cannot show make it not a form: `pattern`, which a person cannot be
/// expected to satisfy unseen, and `default`, a value the server may fill in for a field the
/// user left empty and so never saw.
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

    /// Property keywords that change the kind of value in ways the form cannot show.
    static let unsupportedKeywords = [
        "oneOf", "anyOf", "allOf", "not", "const", "$ref", "items", "properties", "pattern", "default", "dependencies",
    ]
    /// Schema keywords that add to or change the fields beyond `properties`.
    static let unsupportedRootKeywords = [
        "oneOf", "anyOf", "allOf", "not", "$ref", "if", "then", "else", "patternProperties", "dependentSchemas",
        "dependentRequired", "dependencies", "default",
    ]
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
        guard case .object(let members) = schema, members["type"] == .string("object"),
              unsupportedRootKeywords.allSatisfy({ members[$0] == nil }),
              // Extra properties are fine only when the schema forbids them or does not say.
              members["additionalProperties"] == nil || members["additionalProperties"] == .bool(false)
        else { return nil }
        var properties: [String: JSONValue] = [:]
        if let raw = members["properties"] {
            guard case .object(let listed) = raw else { return nil }
            properties = listed
        }
        guard properties.count <= maxFields, let required = required(members["required"], among: properties) else { return nil }
        var fields: [FormField] = []
        for key in properties.keys.sorted() {
            guard isPlain(key, maxLength: maxKey), let property = properties[key], let kind = kind(of: property) else { return nil }
            // A title that would have to be cut or capped is not shown at all: the form is declined.
            let raw = property["title"]?.stringValue
            guard let title = raw.map(cleaned) ?? "", fitsWhole(title, maxLength: maxLabel) else { return nil }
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

    /// `text` made plain and not cut at all, however long: what it would say in full. Nil
    /// when a limit had to change it (`SanitizedText.capped`): then it is never whole.
    private static func cleaned(_ text: String) -> String? {
        let result = TextSanitizer.plainResult(text, maxLength: text.utf8.count + 1)
        return result.capped ? nil : result.text
    }

    /// `text`, already plain, is shown whole within `maxLength`: `TextSanitizer` cuts at
    /// that many characters and also at four times as many bytes, and neither cut happens.
    private static func fitsWhole(_ text: String, maxLength: Int) -> Bool {
        TextSanitizer.plain(text, maxLength: maxLength).utf8.elementsEqual(text.utf8)
    }

    /// Not empty, and unchanged by cleaning, UTF-8 for UTF-8 and with no limit applied: what
    /// the user reads is what is sent.
    private static func isPlain(_ text: String, maxLength: Int) -> Bool {
        let result = TextSanitizer.plainResult(text, maxLength: maxLength)
        return !text.isEmpty && text.count <= maxLength && !result.capped && result.text.utf8.elementsEqual(text.utf8)
    }

    /// An `http` or `https` address with a host and no user part (`https://bank@evil` reads
    /// as the bank), short and free of hidden characters.
    static func isWebAddress(_ url: String) -> Bool {
        guard isPlain(url, maxLength: maxURL), !url.contains(" "), let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), webSchemes.contains(scheme),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil
        else { return false }
        return true
    }

    // MARK: The answer

    /// True for a form `prompt` could have made: a plain message within `maxMessage`, at most
    /// `maxFields` fields with plain, distinct keys and plain labels, each of a kind this
    /// version shows, choices that are short lists of plain strings, and a page that is a web
    /// address. Any other form can only be declined.
    public static func isShownInFull(_ prompt: FormPrompt) -> Bool {
        let keys = prompt.fields.map(\.key)
        guard keys.count <= maxFields, Set(keys).count == keys.count, prompt.url.map(isWebAddress) ?? true,
              prompt.message.isEmpty || isPlain(prompt.message, maxLength: maxMessage)
        else { return false }
        return prompt.fields.allSatisfy { field in
            // A label with a line break would read as a line of its own in `plainText`.
            guard isPlain(field.key, maxLength: maxKey), isPlain(field.label, maxLength: maxLabel) else { return false }
            switch field.kind {
            case .text, .number, .boolean: return true
            case .choice(let choices): return choice(.array(choices.map { .string($0) })) != nil
            case .unknown: return false
            }
        }
    }

    /// `prompt` is the form of this `message` and `url`, with the whole message: an
    /// elicitation names both twice, and a form that says something else than its request is
    /// not what the server asked. A message longer than `maxMessage` is cut in the form, so
    /// the user would not read all of it: that is not carried either. The form's message is
    /// compared with the request's cleaned and not cut at all, so a cut by characters and a
    /// cut by bytes both show. A message a limit had to change (`SanitizedText.capped`) is
    /// never carried. Texts are compared as UTF-8.
    public static func carries(_ prompt: FormPrompt, message: String, url: String?) -> Bool {
        guard let whole = cleaned(message), prompt.message.utf8.elementsEqual(whole.utf8) else { return false }
        switch (prompt.url, url) {
        case (nil, nil): return true
        case (let shown?, let asked?): return shown.utf8.elementsEqual(asked.utf8)
        default: return false
        }
    }

    /// `values` when they fit `prompt`'s fields: no name the form did not show, every
    /// required field present (a required text not empty), every value of its field's kind.
    /// `nil` otherwise, and for a form not shown in full: then nothing is accepted. No values
    /// at all (`nil`: the client sent no form) fit only a form without fields; a form with
    /// fields, even all optional, needs the values the user saw, be they none (`[:]`).
    public static func validated(_ values: [String: JSONValue]?, for prompt: FormPrompt) -> [String: JSONValue]? {
        guard let values = values ?? (prompt.fields.isEmpty ? [:] : nil) else { return nil }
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
