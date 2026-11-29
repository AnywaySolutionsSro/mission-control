import Foundation
import MCProtocol

/// A refused lifecycle request; `message` is safe to show the user.
struct LifecycleFailure: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// A model and effort that passed `ModelCatalog.validate`. `nil` means the agent's default.
struct LaunchChoice: Sendable, Equatable {
    var model: String?
    var effort: String?
}

/// The models and efforts an agent accepts. Everything the host passes to a CLI as a
/// model or effort is checked against this list first.
struct ModelCatalog: Sendable, Equatable {
    let models: [AgentModelOption]
    /// Every effort any model accepts, lowest first.
    let efforts: [String]
    /// Claude also takes full model ids (`claude-opus-5-5`) that are not listed.
    let acceptsClaudeIds: Bool

    static let maxModelBytes = 64
    static let maxModels = 64

    // MARK: Claude (research lifecycle.md §6.1, Claude Code 2.1.332)

    static let claudeEfforts = ["low", "medium", "high", "xhigh", "max", "ultracode"]

    static let claude: ModelCatalog = {
        let entries: [(String, String)] = [
            ("default", "Default"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable"),
            ("opus[1m]", "Opus (1M context)"), ("sonnet[1m]", "Sonnet (1M context)"), ("opusplan", "Opus plan mode"),
        ]
        let models = entries.map {
            AgentModelOption(id: $0.0, label: $0.1, efforts: claudeEfforts, defaultEffort: "medium")
        }
        return ModelCatalog(models: models, efforts: claudeEfforts, acceptsClaudeIds: true)
    }()

    // MARK: Codex (research lifecycle.md §6.2, codex-cli 0.172)

    static let codexEfforts = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    /// Used until `codex debug models` has answered.
    static let codexFallback: ModelCatalog = {
        let slugs = [
            "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
            "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
        ]
        let levels = ["low", "medium", "high", "xhigh"]
        let models = slugs.map { AgentModelOption(id: $0, label: $0, efforts: levels, defaultEffort: "medium") }
        return ModelCatalog(models: models, efforts: levels, acceptsClaudeIds: false)
    }()

    /// A catalog of Codex models, efforts in `codexEfforts` order.
    static func codex(_ models: [AgentModelOption]) -> ModelCatalog {
        let used = Set(models.flatMap(\.efforts))
        return ModelCatalog(models: models, efforts: codexEfforts.filter(used.contains), acceptsClaudeIds: false)
    }

    /// The models a session's agent listed in its catalog (`SessionCatalog.models`), each
    /// checked again: ids and efforts that could not be passed safely are left out. Claude
    /// also keeps taking full model ids. Nil when nothing usable is listed.
    static func listed(_ options: [AgentModelOption], agent: AgentKind) -> ModelCatalog? {
        var seen: Set<String> = []
        let models = options.prefix(maxModels).compactMap { option -> AgentModelOption? in
            guard LaunchRecord.isSafeOption(option.id), seen.insert(option.id).inserted else { return nil }
            return AgentModelOption(
                id: option.id, label: option.label, efforts: option.efforts.filter(LaunchRecord.isSafeOption),
                defaultEffort: option.defaultEffort.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil })
        }
        guard !models.isEmpty else { return nil }
        guard agent == .claude else { return codex(models) }
        var efforts: [String] = []
        for effort in models.flatMap(\.efforts) where !efforts.contains(effort) { efforts.append(effort) }
        return ModelCatalog(models: models, efforts: efforts, acceptsClaudeIds: true)
    }

    /// The built-in list for `agent` (Codex's until its own catalog is read).
    static func curated(for agent: AgentKind) -> ModelCatalog {
        agent == .codex ? .codexFallback : .claude
    }

    // MARK: Validation

    /// Blank values mean "the default". A model must be listed (or, for Claude, a full id);
    /// an effort must be one the model (or, for an unlisted model, any model) accepts.
    func validate(model rawModel: String?, effort rawEffort: String?) -> Result<LaunchChoice, LifecycleFailure> {
        let model = Self.blankToNil(rawModel)
        let effort = Self.blankToNil(rawEffort)
        var allowed = efforts
        if let model {
            if let option = models.first(where: { $0.id == model }) {
                allowed = option.efforts
            } else if !(acceptsClaudeIds && Self.isClaudeModelId(model)) {
                return .failure(LifecycleFailure("unknown model"))
            }
        }
        if let effort, !allowed.contains(effort) {
            return .failure(LifecycleFailure("unknown effort"))
        }
        return .success(LaunchChoice(model: model, effort: effort))
    }

    private static func blankToNil(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// `claude-<word>(-<word>)*` with an optional `[1m]`, lowercase letters, digits and
    /// single dashes or dots, at most `maxModelBytes`.
    static func isClaudeModelId(_ text: String) -> Bool {
        guard text.utf8.count <= maxModelBytes else { return false }
        return text.wholeMatch(of: /claude(?:[-.][a-z0-9]+)+(?:\[1m\])?/) != nil
    }

    /// A model slug: a lowercase letter or digit, then lowercase letters, digits, `.`,
    /// `_` and `-`, at most `maxModelBytes`.
    static func isSlug(_ text: String) -> Bool {
        guard text.utf8.count <= maxModelBytes else { return false }
        return text.wholeMatch(of: /[a-z0-9][a-z0-9._-]*/) != nil
    }

    /// An effort level as Codex writes it: 1 to 16 lowercase letters.
    static func isEffort(_ text: String) -> Bool {
        text.wholeMatch(of: /[a-z]{1,16}/) != nil
    }
}

/// `codex debug models`: the account's model catalog as JSON, either an array or
/// `{"models": [...]}`. Every field is checked; hidden models and malformed entries are
/// skipped. `nil` when nothing usable is in it.
enum CodexModelList {
    static func parse(_ data: Data) -> ModelCatalog? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let entries = (json as? [Any]) ?? ((json as? [String: Any])?["models"] as? [Any]) ?? []
        var seen = Set<String>()
        var models: [AgentModelOption] = []
        for case let entry as [String: Any] in entries.prefix(ModelCatalog.maxModels * 4) {
            guard let option = option(entry), seen.insert(option.id).inserted else { continue }
            models.append(option)
        }
        guard !models.isEmpty else { return nil }
        return ModelCatalog.codex(Array(models.prefix(ModelCatalog.maxModels)))
    }

    private static func option(_ entry: [String: Any]) -> AgentModelOption? {
        guard let slug = entry["slug"] as? String, ModelCatalog.isSlug(slug) else { return nil }
        if let visibility = entry["visibility"], visibility as? String != "list" { return nil }
        let levels = (entry["supported_reasoning_levels"] as? [Any] ?? []).compactMap(level)
        let efforts = ModelCatalog.codexEfforts.filter(levels.contains)
        guard !efforts.isEmpty else { return nil }
        let preferred = entry["default_reasoning_level"] as? String
        let label = (entry["display_name"] as? String).map { TextSanitizer.plain($0, maxLength: 64) } ?? ""
        return AgentModelOption(
            id: slug, label: label.isEmpty ? slug : label, efforts: efforts,
            defaultEffort: preferred.flatMap { efforts.contains($0) ? $0 : nil }
        )
    }

    /// A level is a string or an object with an `effort` string.
    private static func level(_ value: Any) -> String? {
        let text = (value as? String) ?? ((value as? [String: Any])?["effort"] as? String)
        return text.flatMap { ModelCatalog.isEffort($0) ? $0 : nil }
    }
}
