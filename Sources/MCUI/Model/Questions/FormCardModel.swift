import Foundation
import MCProtocol

/// What an MCP server asks the user to fill in (an elicitation, `DecisionRecord.form`),
/// sanitized once so the form card only formats, plus what the user has entered so far.
///
/// A value: every change returns a new model (`setting(_:text:)` and the like), which the
/// card keeps as its own state. `answers` is the only way to the values that are sent: it is
/// `nil` while a required field is empty or a number does not read as one, so the card
/// cannot submit an incomplete form. The keys and choice values stay exactly as the server
/// sent them (they go back to it); every label is cleaned for display.
public struct FormCardModel: Equatable, Sendable {
    public enum Limits {
        /// Fields drawn; a form with more cannot be shown in full and is decline-only.
        public static let fields = 24
        /// Choices per field; past this the form is decline-only.
        public static let choices = 24
        public static let label = 120
        public static let message = 600
        public static let url = 240
        /// Characters the user may type into one field.
        public static let value = 4_000
        /// UTF-8 bytes of a key or a choice value: what is sent back must be bounded too.
        public static let key = 128
        public static let choiceValue = 1_024
    }

    public struct Choice: Equatable, Sendable {
        /// The server's value, sent back as typed.
        public let value: String
        public let label: String
    }

    public enum Kind: Equatable, Sendable {
        case text, number, boolean
        case choice([Choice])
        /// A kind from a newer host: shown as unsupported, never filled in or sent.
        case unsupported
    }

    public struct Field: Equatable, Sendable {
        /// The server's key, which the answer is sent under.
        public let key: String
        public let label: String
        public let kind: Kind
        public let required: Bool
    }

    /// What the user entered in one field.
    public enum Value: Equatable, Sendable {
        case text(String)
        case flag(Bool)
        case choice(Int)
    }

    /// The server's form this card was made from: a draft is used only with the same one.
    public let prompt: FormPrompt
    public let message: String
    /// The page the server asks the user to open, sanitized: shown, never opened by Octopod.
    public let url: String?
    public let fields: [Field]
    /// Every field of the server's form is drawn here: not too many, no key twice, no
    /// oversized choice list. Otherwise the form can only be declined.
    public let isComplete: Bool
    /// No required field is of a kind this version cannot show (`FormPrompt.canBeAccepted`).
    /// Otherwise the user could not fill it in, and the form can only be declined.
    public let canBeAccepted: Bool
    public let values: [String: Value]

    public init(_ prompt: FormPrompt) {
        self.prompt = prompt
        message = CardText.plain(prompt.message, maxLength: Limits.message)
        let url = prompt.url.map { CardText.plain($0, maxLength: Limits.url) }
        self.url = url?.isEmpty == false ? url : nil
        fields = prompt.fields.prefix(Limits.fields).map(Self.field)
        isComplete = Self.fits(prompt)
        canBeAccepted = prompt.canBeAccepted
        values = [:]
    }

    private init(_ base: FormCardModel, values: [String: Value]) {
        prompt = base.prompt
        message = base.message
        url = base.url
        fields = base.fields
        isComplete = base.isComplete
        canBeAccepted = base.canBeAccepted
        self.values = values
    }

    private static func field(_ field: FormField) -> Field {
        let kind: Kind = switch field.kind {
        case .text: .text
        case .number: .number
        case .boolean: .boolean
        case .choice(let options):
            .choice(choices(options.prefix(Limits.choices)))
        case .unknown: .unsupported
        }
        let label = CardText.plain(field.label, maxLength: Limits.label)
        return Field(key: field.key, label: label.isEmpty ? CardText.plain(field.key, maxLength: Limits.label) : label,
                     kind: kind, required: field.required)
    }

    /// The choices, labelled for display. Values that clean up to the same label are told
    /// apart by a number ("main · 2"), picked so that no two labels are ever the same, even
    /// when another choice already reads "main · 2": the user never picks blind.
    static func choices(_ options: ArraySlice<String>) -> [Choice] {
        let labels = options.map { CardText.plain($0, maxLength: Limits.label) }
        var seen: Set<String> = []
        let repeated = Set(labels.filter { !seen.insert($0).inserted })
        var taken = seen
        return zip(options, labels).map { value, label in
            guard repeated.contains(label) else { return Choice(value: value, label: label) }
            var number = 1
            while taken.contains("\(label) · \(number)") { number += 1 }
            let unique = "\(label) · \(number)"
            taken.insert(unique)
            return Choice(value: value, label: unique)
        }
    }

    /// Whether the card shows every part of the form uncut: at most `Limits.fields` fields
    /// with distinct keys of 1–`Limits.key` bytes, and no message, URL, label (or key standing
    /// in for one) or choice that the sanitizer would cut where the card draws it
    /// (`CardText.plainFits`, which also counts its own bounded read). Otherwise the form can
    /// only be declined.
    static func fits(_ prompt: FormPrompt) -> Bool {
        guard prompt.fields.count <= Limits.fields, Set(prompt.fields.map(\.key)).count == prompt.fields.count,
              CardText.plainFits(prompt.message, maxLength: Limits.message),
              CardText.plainFits(prompt.url ?? "", maxLength: Limits.url)
        else { return false }
        return prompt.fields.allSatisfy { field in
            guard (1...Limits.key).contains(field.key.utf8.count), CardText.plainFits(field.label, maxLength: Limits.label),
                  CardText.plainFits(field.key, maxLength: Limits.label)
            else { return false }
            guard case .choice(let options) = field.kind else { return true }
            return !options.isEmpty && options.count <= Limits.choices
                && options.allSatisfy { $0.utf8.count <= Limits.choiceValue && CardText.plainFits($0, maxLength: Limits.label) }
        }
    }

    // MARK: Editing

    public func setting(_ key: String, text: String) -> FormCardModel {
        updating(key, .text(String(text.prefix(Limits.value)))) { $0 == .text || $0 == .number }
    }

    public func setting(_ key: String, flag: Bool) -> FormCardModel {
        updating(key, .flag(flag)) { $0 == .boolean }
    }

    /// Picks choice `index` of the field (`nil` clears it).
    public func setting(_ key: String, choice index: Int?) -> FormCardModel {
        guard let field = fields.first(where: { $0.key == key }), case .choice(let choices) = field.kind else { return self }
        guard let index else { return FormCardModel(self, values: values.filter { $0.key != key }) }
        guard choices.indices.contains(index) else { return self }
        return replacing(key, with: .choice(index))
    }

    private func updating(_ key: String, _ value: Value, accepts: (Kind) -> Bool) -> FormCardModel {
        guard let field = fields.first(where: { $0.key == key }), accepts(field.kind) else { return self }
        return replacing(key, with: value)
    }

    /// A copy whose `key` holds `value`.
    private func replacing(_ key: String, with value: Value) -> FormCardModel {
        var next = values
        next[key] = value
        return FormCardModel(self, values: next)
    }

    public func text(_ key: String) -> String {
        guard case .text(let text) = values[key] else { return "" }
        return text
    }

    public func flag(_ key: String) -> Bool {
        guard case .flag(let flag) = values[key] else { return false }
        return flag
    }

    public func choice(_ key: String) -> Int? {
        guard case .choice(let index) = values[key] else { return nil }
        return index
    }

    // MARK: Answers

    /// The values to send, by key, or `nil` while the form cannot be sent: a required field
    /// is empty, a number does not read as a finite number, the form is not shown in full, or
    /// a required field is of a kind this version cannot show. A switch always has a value; an
    /// optional field left empty, or of an unsupported kind, is left out.
    public var answers: [String: JSONValue]? {
        guard isComplete, canBeAccepted else { return nil }
        var answers: [String: JSONValue] = [:]
        for field in fields {
            switch answer(for: field) {
            case .some(.some(let value)): answers[field.key] = value
            case .some(.none): guard !field.required else { return nil }
            case .none: return nil
            }
        }
        return answers
    }

    public var canSubmit: Bool { answers != nil }

    /// One field's answer: a value, empty (`.some(nil)`), or unreadable (`nil`).
    private func answer(for field: Field) -> JSONValue?? {
        switch field.kind {
        case .boolean:
            return .some(.bool(flag(field.key)))
        case .choice(let choices):
            return .some(choice(field.key).map { .string(choices[$0].value) })
        case .text:
            let typed = text(field.key)
            return .some(typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .string(typed))
        case .number:
            let typed = text(field.key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty else { return .some(nil) }
            guard let number = Self.number(typed) else { return nil }
            return .some(.number(number))
        case .unsupported:
            return .some(nil)
        }
    }

    /// Digits with an optional leading `-` and fraction, built once.
    nonisolated(unsafe) private static let decimal = /-?[0-9]+(\.[0-9]+)?/

    /// 2^53: past it a JSON number no longer holds every integer exactly.
    static let exactIntegers: Double = 9_007_199_254_740_992

    /// A plain decimal (`-12`, `3.5`) as a finite number within ±2^53; nothing else: no hex,
    /// exponent, `inf`, `nan`, sign `+` or spaces.
    static func number(_ text: String) -> Double? {
        guard text.utf8.count <= 64, (try? decimal.wholeMatch(in: text)) != nil, let number = Double(text),
              number.isFinite, abs(number) <= Self.exactIntegers
        else { return nil }
        // Doubles round 2^53 + 1 down to 2^53: a whole number (`7`, or `7.0`) is checked as an
        // integer, from its digits (digits that do not even fit an `Int64` are refused too).
        let whole = text.split(separator: ".", maxSplits: 1)
        let fraction = whole.count > 1 ? whole[1] : ""
        if fraction.allSatisfy({ $0 == "0" }),
           Int64(whole[0]).map({ $0.magnitude > UInt64(Self.exactIntegers) }) != false {
            return nil
        }
        return number
    }

    /// The field that takes the keyboard when the card does: the first one typed into.
    public var firstTypedKey: String? {
        fields.first { $0.kind == .text || $0.kind == .number }?.key
    }

    /// Whether `form` answers `prompt` exactly: only its keys, each with a value of its
    /// field's kind (a choice among its options), and every required field present. The
    /// model checks this again before anything is sent.
    public static func validates(_ form: [String: JSONValue], against prompt: FormPrompt) -> Bool {
        guard fits(prompt), prompt.canBeAccepted else { return false }
        let fields = Dictionary(uniqueKeysWithValues: prompt.fields.map { ($0.key, $0) })
        guard form.keys.allSatisfy({ fields[$0] != nil }) else { return false }
        return prompt.fields.allSatisfy { field in
            guard let value = form[field.key] else { return !field.required }
            return matches(value, field.kind)
        }
    }

    private static func matches(_ value: JSONValue, _ kind: FormField.Kind) -> Bool {
        switch (kind, value) {
        case (.text, .string(let text)): text.count <= Limits.value
        case (.number, .number(let number)): number.isFinite
        case (.boolean, .bool): true
        case (.choice(let options), .string(let picked)): options.contains(picked)
        default: false
        }
    }
}
