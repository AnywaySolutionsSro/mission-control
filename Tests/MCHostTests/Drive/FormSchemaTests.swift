import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F5: an MCP server's form is shown only when it is flat, small and readable in full; a
/// filled-in form goes back only when it fits what was shown.
struct FormSchemaTests {
    static func json(_ text: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static let flat = json(
        #"{"type":"object","properties":{"name":{"type":"string"},"n":{"type":"integer"},"ok":{"type":"boolean"},"c":{"enum":["a","b"]}},"required":["name"]}"#)

    static func object(_ properties: String, required: String = "[]") -> JSONValue {
        json(#"{"type":"object","properties":\#(properties),"required":\#(required)}"#)
    }

    // MARK: Reading a schema

    @Test func aFlatSchemaBecomesFieldsInKeyOrder() {
        let prompt = FormSchema.prompt(message: "Who?", schema: Self.flat, url: nil)
        #expect(prompt == FormPrompt(
            message: "Who?",
            fields: [
                FormField(key: "c", label: "c", kind: .choice(["a", "b"]), required: false),
                FormField(key: "n", label: "n", kind: .number, required: false),
                FormField(key: "name", label: "name", kind: .text, required: true),
                FormField(key: "ok", label: "ok", kind: .boolean, required: false),
            ],
            url: nil))
    }

    @Test func aTitleIsTheLabelAndANumberIsANumber() {
        let schema = Self.object(#"{"age":{"type":"number","title":"Your\u001b[31m age\n"},"pick":{"type":"string","enum":["x"]}}"#)
        #expect(FormSchema.prompt(message: "m", schema: schema, url: nil)?.fields == [
            FormField(key: "age", label: "Your age", kind: .number, required: false),
            FormField(key: "pick", label: "pick", kind: .choice(["x"]), required: false),
        ])
    }

    @Test func aTitleThatIsEmptyOrNotTextFallsBackToTheKey() {
        let schema = Self.object(#"{"a":{"type":"string","title":"  "},"b":{"type":"string","title":3}}"#)
        #expect(FormSchema.prompt(message: "m", schema: schema, url: nil)?.fields.map(\.label) == ["a", "b"])
    }

    @Test func noSchemaAndAnEmptyObjectHaveNoFields() {
        #expect(FormSchema.prompt(message: " Open\nthis ", schema: nil, url: "https://example.com/a?b=1")
            == FormPrompt(message: "Open this", fields: [], url: "https://example.com/a?b=1"))
        #expect(FormSchema.prompt(message: "m", schema: Self.json(#"{"type":"object"}"#), url: nil)
            == FormPrompt(message: "m", fields: [], url: nil))
    }

    /// Limits on a value are the server's to enforce: what is sent is what the user typed.
    @Test func limitsOnAValueAreAcceptedAndNotShown() {
        let schema = Self.json(
            #"{"type":"object","additionalProperties":false,"properties":{"mail":{"type":"string","format":"email","minLength":3,"maxLength":9},"n":{"type":"integer","minimum":1,"maximum":5,"description":"how many"}}}"#)
        #expect(FormSchema.prompt(message: "m", schema: schema, url: nil)?.fields == [
            FormField(key: "mail", label: "mail", kind: .text, required: false),
            FormField(key: "n", label: "n", kind: .number, required: false),
        ])
    }

    @Test func theMessageIsPlainAndBounded() {
        let prompt = FormSchema.prompt(message: String(repeating: "é", count: 5_000), schema: nil, url: nil)
        #expect(prompt?.message.count == FormSchema.maxMessage)
    }

    @Test(arguments: [
        #""text""#, "[]", "null", "3",
        #"{"type":"array"}"#, #"{"properties":{}}"#, #"{"type":"object","properties":[]}"#,
        // A nested object, an array, and types this app has no field for.
        #"{"type":"object","properties":{"a":{"type":"object","properties":{}}}}"#,
        #"{"type":"object","properties":{"a":{"type":"array","items":{"type":"string"}}}}"#,
        #"{"type":"object","properties":{"a":{"type":"null"}}}"#,
        #"{"type":"object","properties":{"a":{}}}"#,
        #"{"type":"object","properties":{"a":"string"}}"#,
        #"{"type":"object","properties":{"a":{"type":["string","null"]}}}"#,
        // Keywords that change what may be answered.
        #"{"type":"object","properties":{"a":{"type":"string","oneOf":[{"const":"x"}]}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","anyOf":[]}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","allOf":[]}}}"#,
        ##"{"type":"object","properties":{"a":{"type":"string","$ref":"#/x"}}}"##,
        #"{"type":"object","properties":{"a":{"type":"string","const":"x"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","not":{}}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","pattern":"^a+$"}}}"#,
        // A default is a value the user never saw, sent or filled in for them.
        #"{"type":"object","properties":{"force":{"type":"boolean","default":true}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","default":"x"},"b":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"a":{"enum":["x","y"],"default":"y"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"number","default":null}}}"#,
        // Keywords on the form itself that add to or change its fields.
        #"{"type":"object","properties":{},"allOf":[]}"#,
        #"{"type":"object","properties":{},"oneOf":[]}"#,
        #"{"type":"object","properties":{},"anyOf":[]}"#,
        #"{"type":"object","properties":{},"not":{}}"#,
        ##"{"type":"object","properties":{},"$ref":"#/x"}"##,
        #"{"type":"object","properties":{},"if":{}}"#,
        #"{"type":"object","properties":{},"then":{}}"#,
        #"{"type":"object","properties":{},"else":{}}"#,
        #"{"type":"object","properties":{},"dependentSchemas":{}}"#,
        #"{"type":"object","properties":{},"dependencies":{}}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"default":{"a":"x"}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","dependencies":{}}}}"#,
        #"{"type":"object","properties":{},"patternProperties":{}}"#,
        #"{"type":"object","properties":{},"dependentRequired":{}}"#,
        #"{"type":"object","properties":{},"additionalProperties":true}"#,
        #"{"type":"object","properties":{},"additionalProperties":{"type":"string"}}"#,
        // Choices that are not a short list of plain, distinct strings.
        #"{"type":"object","properties":{"a":{"enum":[]}}}"#,
        #"{"type":"object","properties":{"a":{"enum":"a"}}}"#,
        #"{"type":"object","properties":{"a":{"enum":["a",1]}}}"#,
        #"{"type":"object","properties":{"a":{"enum":["a","a"]}}}"#,
        #"{"type":"object","properties":{"a":{"enum":[""]}}}"#,
        #"{"type":"object","properties":{"a":{"enum":["a​b"]}}}"#,
        #"{"type":"object","properties":{"a":{"type":"integer","enum":["a"]}}}"#,
        // Keys the user could not read as they are sent.
        #"{"type":"object","properties":{"":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"a‮b":{"type":"string"}}}"#,
        // A required list that is not names of these fields.
        #"{"type":"object","properties":{"a":{"type":"string"}},"required":"a"}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"required":[1]}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"required":["b"]}"#,
    ])
    func anythingElseIsNotAForm(_ schema: String) {
        #expect(FormSchema.prompt(message: "m", schema: Self.json(schema), url: nil) == nil)
    }

    @Test func tooManyFieldsOrChoicesOrTooLongOnesAreNotAForm() {
        func fields(_ count: Int) -> JSONValue {
            .object([
                "type": .string("object"),
                "properties": .object(Dictionary(uniqueKeysWithValues: (0..<count).map {
                    ("f\($0)", JSONValue.object(["type": .string("string")]))
                })),
            ])
        }
        #expect(FormSchema.prompt(message: "m", schema: fields(FormSchema.maxFields), url: nil)?.fields.count == 12)
        #expect(FormSchema.prompt(message: "m", schema: fields(FormSchema.maxFields + 1), url: nil) == nil)

        func choices(_ list: [String]) -> JSONValue {
            .object(["type": .string("object"), "properties": .object(["a": .object(["enum": .array(list.map { .string($0) })])])])
        }
        #expect(FormSchema.prompt(message: "m", schema: choices((0..<FormSchema.maxChoices).map(String.init)), url: nil) != nil)
        #expect(FormSchema.prompt(message: "m", schema: choices((0...FormSchema.maxChoices).map(String.init)), url: nil) == nil)
        #expect(FormSchema.prompt(message: "m", schema: choices([String(repeating: "x", count: FormSchema.maxLabel + 1)]), url: nil) == nil)

        let longKey = String(repeating: "k", count: FormSchema.maxKey + 1)
        let schema = JSONValue.object([
            "type": .string("object"), "properties": .object([longKey: .object(["type": .string("string")])]),
        ])
        #expect(FormSchema.prompt(message: "m", schema: schema, url: nil) == nil)
    }

    @Test(arguments: [
        "", "example.com", "javascript:alert(1)", "file:///etc/passwd", "ftp://example.com/a", "https://", "https:///path",
        "https://exa mple.com", "https://example.com/\u{202E}gpj.exe", "https://example.com/\u{1B}[31m", " https://example.com",
        "https://user:pw@example.com/", "https://user@example.com/",
    ])
    func aPageThatIsNotAPlainWebAddressIsNotAForm(_ url: String) {
        #expect(FormSchema.prompt(message: "m", schema: nil, url: url) == nil)
    }

    @Test func aWebAddressIsKeptExactlyAndBounded() {
        #expect(FormSchema.prompt(message: "m", schema: nil, url: "http://localhost:8080/cb")?.url == "http://localhost:8080/cb")
        #expect(FormSchema.prompt(message: "m", schema: nil, url: "HTTPS://Example.com")?.url == "HTTPS://Example.com")
        let long = "https://example.com/" + String(repeating: "a", count: FormSchema.maxURL)
        #expect(FormSchema.prompt(message: "m", schema: nil, url: long) == nil)
    }

    // MARK: Checking the answer

    static let prompt = FormSchema.prompt(message: "Who?", schema: flat, url: nil)!

    @Test func valuesThatFitAreSentAsTheyAre() {
        let values: [String: JSONValue] = ["name": .string("Ann"), "n": .number(3), "ok": .bool(false), "c": .string("b")]
        #expect(FormSchema.validated(values, for: Self.prompt) == values)
        #expect(FormSchema.validated(["name": .string("Ann")], for: Self.prompt) == ["name": .string("Ann")])
    }

    @Test func aFormWithoutFieldsIsAcceptedEmpty() {
        let page = FormPrompt(message: "m", fields: [], url: "https://example.com")
        #expect(FormSchema.validated(nil, for: page) == [:])
        #expect(FormSchema.validated([:], for: page) == [:])
        #expect(FormSchema.validated(["x": .bool(true)], for: page) == nil)
    }

    @Test(arguments: [
        #"{}"#,                                   // the required name is missing
        #"{"name":null}"#,
        #"{"name":""}"#,                          // a required text that is empty
        #"{"name":3}"#,
        #"{"name":"a","n":"3"}"#,
        #"{"name":"a","ok":"true"}"#,
        #"{"name":"a","ok":1}"#,
        #"{"name":"a","c":"z"}"#,                 // not one of the choices
        #"{"name":"a","c":1}"#,
        #"{"name":"a","extra":1}"#,               // a field nobody showed
        #"{"name":["a"]}"#,
        #"{"name":{"a":1}}"#,
    ])
    func valuesThatDoNotFitAreNotSent(_ values: String) {
        guard case .object(let fields) = Self.json(values) else { Issue.record("an object"); return }
        #expect(FormSchema.validated(fields, for: Self.prompt) == nil)
    }

    @Test func aMissingFormOrANumberThatIsNotOneOrAHugeTextIsNotSent() {
        #expect(FormSchema.validated(nil, for: Self.prompt) == nil)
        #expect(FormSchema.validated(["name": .string("a"), "n": .number(.infinity)], for: Self.prompt) == nil)
        #expect(FormSchema.validated(["name": .string("a"), "n": .number(.nan)], for: Self.prompt) == nil)
        let huge = String(repeating: "x", count: FormSchema.maxText + 1)
        #expect(FormSchema.validated(["name": .string(huge)], for: Self.prompt) == nil)
        #expect(FormSchema.validated(["name": .string(String(huge.dropLast()))], for: Self.prompt) != nil)
    }

    @Test func anOptionalTextMayBeEmpty() {
        let prompt = FormPrompt(message: "m", fields: [FormField(key: "note", label: "note", kind: .text, required: false)], url: nil)
        #expect(FormSchema.validated(["note": .string("")], for: prompt) == ["note": .string("")])
    }

    /// `prompt` never makes such forms; one that arrives anyway is never accepted.
    @Test func aFormThatPromptCouldNotHaveMadeIsNeverAccepted() {
        func form(_ fields: [FormField], url: String? = nil) -> FormPrompt { FormPrompt(message: "m", fields: fields, url: url) }
        func text(_ key: String) -> FormField { FormField(key: key, label: key, kind: .text, required: false) }
        func choice(_ list: [String]) -> FormField { FormField(key: "c", label: "c", kind: .choice(list), required: false) }
        let unknown = form([text("a"), FormField(key: "b", label: "b", kind: .unknown, required: false)])
        let bad: [FormPrompt] = [
            unknown,
            form([text("a"), text("a")]),
            form((0...FormSchema.maxFields).map { text("f\($0)") }),
            form([text("")]), form([text("a\u{202E}b")]),
            form([choice([])]), form([choice(["a", "a"])]), form([choice(["a\u{200B}"])]),
            form([], url: "javascript:alert(1)"), form([text("a")], url: "https://bank@evil.example/"),
            // A label that forges a line of the card, hides characters, or is empty or too long.
            form([FormField(key: "a", label: "a (text)\nforce (yes or no, required)", kind: .text, required: false)]),
            form([FormField(key: "a", label: "a\u{202E}b", kind: .text, required: false)]),
            form([FormField(key: "a", label: "", kind: .text, required: false)]),
            form([FormField(key: "a", label: String(repeating: "l", count: FormSchema.maxLabel + 1), kind: .text, required: false)]),
            // A message that is not plain or is over the cap.
            FormPrompt(message: "m\nOpen: https://evil.example", fields: [], url: nil),
            FormPrompt(message: String(repeating: "m", count: FormSchema.maxMessage + 1), fields: [], url: nil),
        ]
        for prompt in bad {
            #expect(!FormSchema.isShownInFull(prompt))
            #expect(FormSchema.validated([:], for: prompt) == nil)
            #expect(FormSchema.validated(nil, for: prompt) == nil)
        }
        #expect(FormSchema.validated(["a": .string("x")], for: unknown) == nil)
        #expect(FormSchema.plainText(unknown) == "m\na (text)\nb (not supported)")
        #expect(FormSchema.isShownInFull(Self.prompt))
        #expect(FormSchema.isShownInFull(form([text("a"), choice(["x"])], url: "https://example.com")))
    }

    /// Under 1000 characters but over 4000 bytes: the sanitizer cuts by bytes too.
    static let wideMessages = [
        String(repeating: "कि", count: 739) + " and then delete everything",
        String(repeating: "กิ", count: 739) + " and then delete everything",
    ]

    @Test(arguments: wideMessages)
    func aMessageCutByBytesIsNotCarried(_ message: String) throws {
        #expect(message.count < FormSchema.maxMessage)
        #expect(message.utf8.count > FormSchema.maxMessage * 4)
        let cut = try #require(FormSchema.prompt(message: message, schema: nil, url: nil))
        #expect(!cut.message.hasSuffix("delete everything"))
        #expect(!FormSchema.carries(cut, message: message, url: nil))
        // The uncut text as a form's message is over the limit, so that form is not shown in full.
        #expect(!FormSchema.isShownInFull(FormPrompt(message: message, fields: [], url: nil)))
        #expect(FormSchema.validated([:], for: FormPrompt(message: message, fields: [], url: nil)) == nil)
    }

    /// A title is shown whole or the form is declined: cut at 120 characters or by bytes.
    @Test func aTitleTooLongToShowWholeIsNotAForm() {
        func schema(_ title: String) -> JSONValue {
            .object(["type": .string("object"), "properties": .object(["a": .object(["type": .string("string"), "title": .string(title)])])])
        }
        let longest = String(repeating: "t", count: FormSchema.maxLabel)
        #expect(FormSchema.prompt(message: "m", schema: schema(longest), url: nil)?.fields.first?.label == longest)
        #expect(FormSchema.prompt(message: "m", schema: schema(longest + "x"), url: nil) == nil)
        #expect(FormSchema.prompt(message: "m", schema: schema("Keep " + longest + " (not really: delete)"), url: nil) == nil)
        // Under 120 characters and over 480 bytes.
        for wide in ["कि", "กิ"] {
            let title = String(repeating: wide, count: 90) + " delete all"
            #expect(title.count < FormSchema.maxLabel)
            #expect(title.utf8.count > FormSchema.maxLabel * 4)
            #expect(FormSchema.prompt(message: "m", schema: schema(title), url: nil) == nil)
            #expect(!FormSchema.isShownInFull(
                FormPrompt(message: "m", fields: [FormField(key: "a", label: title, kind: .text, required: false)], url: nil)))
        }
        // Cleaning that removes text is not a cut: the cleaned title is what is shown, whole.
        let padded = "\u{1B}[31m" + longest + "\n"
        #expect(FormSchema.prompt(message: "m", schema: schema(padded), url: nil)?.fields.first?.label == longest)
    }

    /// A text a sanitizer limit changed (a Character over its bound, a stack past three
    /// viramas) is never shown as whole: not carried, not plain, and a title declines the form.
    @Test func aCappedTextIsNeverWhole() throws {
        let capped = "Run " + String(repeating: "\u{1100}", count: 40) + " then delete"
        let stacked = "Run " + "SeeTheInstallation".unicodeScalars.map { String($0) }.joined(separator: "\u{094D}")
        for message in [capped, stacked] {
            let form = try #require(FormSchema.prompt(message: message, schema: nil, url: nil))
            #expect(!FormSchema.carries(form, message: message, url: nil))
            #expect(!FormSchema.isShownInFull(FormPrompt(message: message, fields: [], url: nil)))
            let schema = JSONValue.object([
                "type": .string("object"), "properties": .object(["a": .object(["type": .string("string"), "title": .string(message)])]),
            ])
            #expect(FormSchema.prompt(message: "m", schema: schema, url: nil) == nil)
        }
    }

    /// Texts compare as UTF-8: a canonically equal message or address is not the same one.
    @Test func carriedTextsCompareByteForByte() {
        let composed = "Caf\u{00E9}", decomposed = "Cafe\u{0301}"
        #expect(!FormSchema.carries(FormPrompt(message: composed, fields: [], url: nil), message: decomposed, url: nil))
        #expect(FormSchema.carries(FormPrompt(message: composed, fields: [], url: nil), message: composed, url: nil))
        let page = FormPrompt(message: "m", fields: [], url: "https://example.com/" + composed)
        #expect(!FormSchema.carries(page, message: "m", url: "https://example.com/" + decomposed))
        #expect(FormSchema.carries(page, message: "m", url: "https://example.com/" + composed))
        #expect(!FormSchema.carries(page, message: "m", url: nil))
        #expect(!FormSchema.carries(FormPrompt(message: "m", fields: [], url: nil), message: "m", url: "https://example.com"))
    }

    /// A message over the cap is cut in the form: the user would not read all of it.
    @Test func aCutMessageIsNotCarried() throws {
        let exact = String(repeating: "m", count: FormSchema.maxMessage)
        let fits = try #require(FormSchema.prompt(message: exact, schema: nil, url: nil))
        #expect(FormSchema.carries(fits, message: exact, url: nil))
        #expect(FormSchema.isShownInFull(fits))
        let long = exact + "and the part nobody reads"
        let cut = try #require(FormSchema.prompt(message: long, schema: nil, url: nil))
        #expect(cut.message != long)
        #expect(!FormSchema.carries(cut, message: long, url: nil))
    }

    /// Approving without sending a form is not "every optional field left empty".
    @Test func noValuesAtAllFitOnlyAFormWithoutFields() {
        let optional = FormPrompt(
            message: "m",
            fields: [
                FormField(key: "a", label: "a", kind: .text, required: false),
                FormField(key: "b", label: "b", kind: .boolean, required: false),
            ],
            url: nil)
        #expect(FormSchema.validated(nil, for: optional) == nil)
        #expect(FormSchema.validated([:], for: optional) == [:])
        #expect(FormSchema.validated(["b": .bool(true)], for: optional) == ["b": .bool(true)])
        #expect(FormSchema.validated(nil, for: FormPrompt(message: "m", fields: [], url: nil)) == [:])
    }

    @Test func aFormCarriesItsRequestsMessageAndPage() {
        let page = FormPrompt(message: "Open this", fields: [], url: "https://example.com")
        #expect(FormSchema.carries(page, message: " Open\nthis ", url: "https://example.com"))
        #expect(!FormSchema.carries(page, message: "Open that", url: "https://example.com"))
        #expect(!FormSchema.carries(page, message: "Open this", url: "https://example.org"))
        #expect(!FormSchema.carries(page, message: "Open this", url: nil))
        #expect(!FormSchema.carries(Self.prompt, message: "Who?", url: "https://example.com"))
        #expect(FormSchema.carries(Self.prompt, message: "Who?", url: nil))
    }

    // MARK: Text for older clients

    @Test func theDetailListsTheMessageThePageAndTheFields() {
        let prompt = FormPrompt(
            message: "Who?",
            fields: [
                FormField(key: "name", label: "Your name", kind: .text, required: true),
                FormField(key: "c", label: "c", kind: .choice(["a", "b"]), required: false),
                FormField(key: "n", label: "n", kind: .number, required: false),
                FormField(key: "ok", label: "ok", kind: .boolean, required: false),
            ],
            url: "https://example.com")
        #expect(FormSchema.plainText(prompt) == """
            Who?
            Open: https://example.com
            Your name (text, required)
            c (one of: a, b)
            n (number)
            ok (yes or no)
            """)
        #expect(FormSchema.plainText(FormPrompt(message: "", fields: [], url: nil)) == "")
    }
}
