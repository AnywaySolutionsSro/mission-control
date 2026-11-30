import MCProtocol
import SwiftUI

/// Add or edit a server: its name and scope, a program with its arguments and environment,
/// or an address with its headers. Values are typed into secure fields and never shown again;
/// an edit keeps a value the user leaves empty. The problem with the form, if any, is said
/// under it, by the same rules the host applies. Save asks the host for the commands; nothing
/// runs from here.
struct McpServerFormView: View {
    let mcp: McpServersModel
    let draft: McpServerDraft

    static let keptPlaceholder = "Unchanged"
    static let valuePlaceholder = "Value"
    static let argsPlaceholder = "One argument per line"

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.md) {
                    row("Name") { SetupField(placeholder: "my-server", text: bind(\.name), mono: true) }
                    row("Kept") { choices(draft.scopes, selected: draft.scope, label: McpServerEntryRow.scopeText) { set(\.scope, $0) } }
                    row("Kind") { choices(draft.transports, selected: draft.transport, label: Self.kindText) { set(\.transport, $0) } }
                    if draft.transport == .stdio {
                        programFields
                    } else {
                        addressFields
                    }
                }
            }
            footer
        }
    }

    @ViewBuilder private var programFields: some View {
        row("Program") { SetupField(placeholder: "npx", text: bind(\.command), mono: true) }
        row("Arguments") {
            TextEditor(text: bind(\.args))
                .font(Typography.monoSmall)
                .scrollContentBackground(.hidden)
                .frame(height: 72)
                .padding(Metrics.xs)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if draft.args.isEmpty {
                        Text(verbatim: Self.argsPlaceholder).font(Typography.small).foregroundStyle(Palette.textTertiary)
                            .padding(Metrics.sm).allowsHitTesting(false)
                    }
                }
        }
        settings("Environment", \.env, namePlaceholder: "API_TOKEN")
    }

    @ViewBuilder private var addressFields: some View {
        row("Address") { SetupField(placeholder: "https://example.com/mcp", text: bind(\.url), mono: true) }
        if draft.offersHeaders {
            settings("Headers", \.headers, namePlaceholder: "Authorization")
        } else {
            SettingsNote(symbol: "info.circle", text: "Codex signs in to a server at an address with Sign in; it takes no headers from Octopod.")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let problem = draft.problem {
                Text(verbatim: problem).font(Typography.small).foregroundStyle(Palette.warning)
            }
            HStack(spacing: Metrics.sm) {
                Spacer()
                Button(action: mcp.cancel) { PillLabel(title: "Cancel", symbol: nil, key: "esc") }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .keyboardShortcut(.cancelAction)
                Button(action: mcp.submit) {
                    PillLabel(title: "Show the command", symbol: nil, key: AssistantKeys.hint(for: .confirm, in: .mcpServers))
                }
                .buttonStyle(PillStyle(kind: .primary))
                .keyboardShortcut(AssistantKeys.keyboardShortcut(for: .confirm, in: .mcpServers))
                .disabled(draft.problem != nil)
                .fixedSize()
            }
        }
    }

    // MARK: Pieces

    private func row(_ title: String, @ViewBuilder _ field: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(verbatim: title).font(Typography.small.weight(.semibold)).foregroundStyle(Palette.textTertiary)
                .frame(width: 84, alignment: .trailing)
            field()
        }
    }

    private func choices<Value: Hashable>(
        _ values: [Value], selected: Value, label: @escaping (Value) -> String, pick: @escaping (Value) -> Void
    ) -> some View {
        HStack(spacing: Metrics.xxs) {
            ForEach(values, id: \.self) { value in
                OptionChip(title: label(value), symbol: nil, isSelected: value == selected, action: { pick(value) })
            }
        }
    }

    private func settings(_ title: String, _ path: WritableKeyPath<McpServerDraft, [McpDraftSetting]>, namePlaceholder: String) -> some View {
        row(title) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                ForEach(draft[keyPath: path]) { setting in
                    McpSettingRow(
                        setting: setting, namePlaceholder: namePlaceholder,
                        onChange: { changed in replace(path, changed) }, onRemove: { remove(path, setting.id) })
                }
                Button(action: { add(path) }) { PillLabel(title: "Add", symbol: "plus", key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .fixedSize()
            }
        }
    }

    static func kindText(_ transport: McpTransport) -> String {
        switch transport {
        case .stdio: "Program"
        case .http: "HTTP address"
        case .sse: "SSE address"
        case .unknown: "Other"
        }
    }

    // MARK: Edits

    private func bind(_ path: WritableKeyPath<McpServerDraft, String>) -> Binding<String> {
        let (mcp, draft) = (mcp, draft)
        return Binding(get: { draft[keyPath: path] }, set: { value in
            var next = draft
            next[keyPath: path] = value
            mcp.update(next)
        })
    }

    private func set<Value>(_ path: WritableKeyPath<McpServerDraft, Value>, _ value: Value) {
        var next = draft
        next[keyPath: path] = value
        mcp.update(next)
    }

    private func add(_ path: WritableKeyPath<McpServerDraft, [McpDraftSetting]>) {
        set(path, draft[keyPath: path] + [McpDraftSetting()])
    }

    private func replace(_ path: WritableKeyPath<McpServerDraft, [McpDraftSetting]>, _ changed: McpDraftSetting) {
        set(path, draft[keyPath: path].map { $0.id == changed.id ? changed : $0 })
    }

    private func remove(_ path: WritableKeyPath<McpServerDraft, [McpDraftSetting]>, _ id: UUID) {
        set(path, draft[keyPath: path].filter { $0.id != id })
    }
}

/// One variable or header: its name, and its value in a secure field ("Unchanged" when an
/// edit keeps it).
struct McpSettingRow: View {
    let setting: McpDraftSetting
    let namePlaceholder: String
    let onChange: (McpDraftSetting) -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: Metrics.xs) {
            SetupField(placeholder: namePlaceholder, text: field(\.name), mono: true)
                .frame(width: 170)
            SecureField(setting.keeps ? McpServerFormView.keptPlaceholder : McpServerFormView.valuePlaceholder, text: field(\.value))
                .textFieldStyle(.plain)
                .font(Typography.monoSmall)
                .padding(.horizontal, Metrics.md)
                .frame(height: Metrics.controlHeight + 4)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            Button(action: onRemove) { Image(systemName: "minus.circle") }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textSecondary)
                .help("Remove")
        }
    }

    private func field(_ path: WritableKeyPath<McpDraftSetting, String>) -> Binding<String> {
        let (setting, onChange) = (setting, onChange)
        return Binding(get: { setting[keyPath: path] }, set: { value in
            var next = setting
            next[keyPath: path] = value
            onChange(next)
        })
    }
}
