import Foundation
import MCProtocol

/// What MCP changes say, and the values they carry.
extension McpConfigService {
    static let refusedChange = "The agent's CLI refused the change."

    static func word(_ step: McpCommandBuilder.Step) -> String {
        if case .add = step { "add" } else { "remove" }
    }

    static func doneText(_ change: McpChange) -> String {
        switch change {
        case .add(let spec): "Added " + spec.name + ". New sessions use it; restart a running session to use it there."
        case .replace(_, _, let spec): "Saved " + spec.name + ". New sessions use it; restart a running session to use it there."
        case .remove(let name, _): "Removed " + name + ". Running sessions keep it until they restart."
        }
    }

    /// Every value `change` carries.
    static func secrets(of change: McpChange) -> [String] {
        let spec: McpServerSpec? = switch change {
        case .add(let spec), .replace(_, _, let spec): spec
        case .remove: nil
        }
        return ((spec?.env ?? []) + (spec?.headers ?? [])).compactMap(\.value)
    }

    /// The CLI's words (stderr, else stdout), every secret masked before anything is cut
    /// (`McpMask`), on one line.
    static func said(_ output: HookProcessOutput, masking secrets: [String]) -> String {
        let raw = String(decoding: output.stderr.isEmpty ? output.stdout : output.stderr, as: UTF8.self)
        return TextSanitizer.plain(McpMask.apply(raw, hiding: secrets), maxLength: McpListReader.maxIssue)
    }

    /// `change` with every value an edit kept (`McpSetting.value` nil) taken from `current`,
    /// the server as its CLI shows it now. Fails, naming the setting, when one is not there or
    /// looks masked or cut (`looksMasked`): such a value is never written back.
    static func filled(_ change: McpChange, from current: McpServerDetails?) -> Result<McpChange, McpKeptValueMissing> {
        guard case .replace(let name, let scope, let spec) = change else { return .success(change) }
        func fill(_ settings: [McpSetting], header: Bool) throws(McpKeptValueMissing) -> [McpSetting] {
            try settings.map { setting throws(McpKeptValueMissing) in
                if setting.value != nil { return setting }
                guard let value = current?.value(of: setting.name, header: header), !looksMasked(value) else {
                    throw McpKeptValueMissing(name: setting.name)
                }
                return McpSetting(name: setting.name, value: value)
            }
        }
        do throws(McpKeptValueMissing) {
            let full = McpServerSpec(
                name: spec.name, scope: spec.scope, transport: spec.transport, command: spec.command, args: spec.args,
                env: try fill(spec.env, header: false), url: spec.url, headers: try fill(spec.headers, header: true),
                bearerTokenEnvVar: spec.bearerTokenEnvVar)
            return .success(.replace(name: name, scope: scope, with: full))
        } catch {
            return .failure(error)
        }
    }

    /// A value a CLI shows masked or cut (`•••`, `…`, `*****`): not the real one.
    static func looksMasked(_ value: String) -> Bool {
        value.contains("•") || value.contains("…") || value.contains("*****")
    }
}

extension McpServerDetails {
    /// The server as an add would write it back, or nil when it cannot be written as it is:
    /// a place or kind Octopod does not write, or anything cut.
    /// Nil too when a value looks masked or cut (`looksMasked`): it would be written as such.
    var restoreSpec: McpServerSpec? {
        guard !isCut, McpValidation.scopes(for: .claude).contains(scope), McpValidation.transports(for: .claude).contains(transport),
              !secrets.contains(where: McpConfigService.looksMasked)
        else { return nil }
        return McpServerSpec(
            name: name, scope: scope, transport: transport, command: transport == .stdio ? command : nil, args: args,
            env: env.map { McpSetting(name: $0.name, value: $0.value) }, url: transport == .stdio ? nil : url,
            headers: headers.map { McpSetting(name: $0.name, value: $0.value) }, bearerTokenEnvVar: bearerTokenEnvVar)
    }
}
