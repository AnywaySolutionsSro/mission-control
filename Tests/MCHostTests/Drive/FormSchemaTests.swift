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

    /// `prompt` never makes an unknown field; a form that has one anyway is never accepted.
    @Test func aFormWithAFieldOfAnUnknownKindIsNeverAccepted() {
        let prompt = FormPrompt(
            message: "m",
            fields: [
                FormField(key: "a", label: "a", kind: .text, required: false),
                FormField(key: "b", label: "b", kind: .unknown, required: false),
            ],
            url: nil)
        #expect(!FormSchema.isShownInFull(prompt))
        #expect(FormSchema.isShownInFull(Self.prompt))
        #expect(FormSchema.validated(["a": .string("x")], for: prompt) == nil)
        #expect(FormSchema.validated(["b": .string("x")], for: prompt) == nil)
        #expect(FormSchema.validated(nil, for: prompt) == nil)
        #expect(FormSchema.plainText(prompt) == "m\na (text)\nb (not supported)")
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
