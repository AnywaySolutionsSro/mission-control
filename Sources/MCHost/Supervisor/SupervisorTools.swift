import Foundation
import MCProtocol

/// The tools the supervisor's model may call. Three read-only file tools run by the host in
/// Swift inside the project root (no shell, no writes, no network); for ideas runs
/// `submit_ideas`, whose input is the structured answer; for chat runs `propose_session`,
/// which only proposes (`SessionProposal`).
enum SupervisorTools {
    static let readFile = "read_file"
    static let listDirectory = "list_dir"
    static let search = "search"
    static let submitIdeas = "submit_ideas"
    /// Bytes of tool output one run may receive in total.
    static let maxRunBytes = 256 << 10
    /// Tool calls run from one model response; the rest are answered "refused" unrun, so
    /// one reply cannot queue unbounded file work on the host.
    static let maxCallsPerResponse = 8
    static let tooManyCalls = "refused: at most \(maxCallsPerResponse) tool calls per reply; ask again for the rest"

    static func definitions(for kind: SupervisorRunKind) -> [JSONValue] {
        let readTools: [JSONValue] = [
            tool(readFile, "Read lines of a text file in the project. Paths are relative to the project root.",
                 properties: ["path": string, "offset": integer("First line, 1-based"), "limit": integer("At most 400 lines")],
                 required: ["path"]),
            tool(listDirectory, "List a directory in the project. Use \".\" for the root.",
                 properties: ["path": string], required: ["path"]),
            tool(search, "Find lines holding a literal text (case-insensitive) under a path in the project.",
                 properties: ["pattern": string, "path": string], required: ["pattern"]),
        ]
        switch kind {
        case .summary:
            return readTools
        case .chat:
            return readTools + [SessionProposal.definition]
        case .ideas:
            return readTools + [.object([
                "name": .string(submitIdeas),
                "description": .string("Submit your ideas. Call this exactly once, as your final answer."),
                "input_schema": ideaSchema,
            ])]
        }
    }

    static let ideaSchema: JSONValue = try! JSONDecoder().decode(JSONValue.self, from: Data(IdeaSchema.json.utf8))

    private static let string: JSONValue = .object(["type": .string("string")])

    private static func integer(_ description: String) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description)])
    }

    private static func tool(_ name: String, _ description: String, properties: [String: JSONValue], required: [String])
        -> JSONValue
    {
        .object([
            "name": .string(name),
            "description": .string(description),
            "input_schema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
        ])
    }

    /// Runs one read tool. The text is untrusted (repository content); `remaining` is the
    /// run's tool-output allowance, reduced by what is returned.
    static func execute(_ name: String, input: JSONValue, files: ProjectFiles?, remaining: inout Int)
        -> (text: String, isError: Bool)
    {
        guard let files else { return ("refused: no project is attached, so nothing can be read", true) }
        guard remaining > 0 else { return ("refused: this run has read all it may", true) }
        let result: Result<String, ProjectFiles.Failure>
        switch (name, input["path"]?.stringValue, input["pattern"]?.stringValue) {
        case (readFile, let path?, _):
            result = files.readFile(path, offset: int(input["offset"]), limit: int(input["limit"]))
        case (listDirectory, let path?, _):
            result = files.listDirectory(path)
        case (search, _, let pattern?):
            result = files.search(pattern, in: input["path"]?.stringValue)
        default:
            return ("unknown tool or missing arguments", true)
        }
        switch result {
        case .success(let text):
            let bounded = SupervisorText.bounded(text, maxBytes: remaining)
            remaining -= max(bounded.utf8.count, 1)
            return (bounded, false)
        case .failure(let failure):
            return (failure.message, true)
        }
    }

    private static func int(_ value: JSONValue?) -> Int? {
        guard case .number(let number)? = value, number.isFinite, abs(number) < 1e9 else { return nil }
        return Int(number)
    }
}
