import Foundation
import MCProtocol

/// `propose_config_change` (spec §15.4) writes nothing. The host builds the change from the
/// model's exact edits (`ConfigChangePolicy.build`): it reads the file, applies them, checks
/// the result and makes the diff, and the card shows that diff. Only the user's click
/// writes it.
extension DoctorProposalTools {
    static let proposeConfigChange = "propose_config_change"
    static let noHome = ToolRefusal("refused: the doctor has no home folder to read")
    static let configChangeGuidance = "When you know the fix, call \(proposeConfigChange) with exact edits. You cannot change "
        + "permissions, credentials or environment values; describe such a fix in words instead."

    static let configChange = SupervisorTool(
        name: proposeConfigChange,
        description: "Propose a fix to the agents' config for the user to apply. Each file: a target, and edits (exact old "
            + "text, found once, and its new text) or content for a new file. Hooks, plugins and MCP server commands cannot "
            + "change: describe those fixes. Nothing is written until the user applies it.",
        inputSchema: SupervisorTool.schema(["files": filesSchema], required: ["files"]),
        kinds: [.doctor], needsProject: false, worksInPanel: true, handler: .propose(proposeChange(_:_:)))

    private static let filesSchema: JSONValue = .object([
        "type": .string("array"), "minItems": .number(1), "maxItems": .number(Double(ConfigChangePolicy.maxFiles)),
        "items": SupervisorTool.schema(
            [
                "target": .object(["type": .string("string"), "enum": .array(WritableTarget.allCases.map { .string($0.rawValue) })]),
                "path": SupervisorTool.string("Optional: the target's own file, as written in the config"),
                "edits": .object([
                    "type": .string("array"), "maxItems": .number(Double(ConfigChangePolicy.maxEdits)),
                    "items": SupervisorTool.schema(["old": SupervisorTool.string, "new": SupervisorTool.string], required: ["old", "new"]),
                ]),
                "content": SupervisorTool.string("The whole text of a file that does not exist yet"),
            ],
            required: ["target"]),
    ])

    /// The change the host built, for the user to apply.
    @Sendable static func proposeChange(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let roots = AgentConfigRoots.resolved(home: context.home, project: context.files?.root) else { return .failure(noHome) }
        let changes: [PlannedChange]
        do {
            changes = try ConfigChangePolicy.build(input, roots: roots)
        } catch {
            return .failure(ToolRefusal("refused: " + error.text))
        }
        let touchesProject = changes.contains { WritableTarget(rawValue: $0.wire.target)?.isProjectScope == true }
        return .success(.configChange(
            files: changes.map(\.wire), backupFolder: ConfigBackups.name(for: UUID(), at: Date()),
            projectPath: touchesProject ? context.projectPath : nil))
    }
}
