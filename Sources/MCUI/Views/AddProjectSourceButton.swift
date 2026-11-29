import SwiftUI

/// "Add project…" wherever projects are listed (W4-ROOTS, P1): opens Settings on Projects
/// with the add flow's path field focused, where a folder inside a source becomes a project.
struct AddProjectSourceButton: View {
    enum Style {
        /// The sidebar's Projects header: a small plus.
        case icon
        /// Under a list, or in an empty state: a quiet text button.
        case text
    }

    let model: AppModel
    let style: Style
    @Environment(\.openSettings) private var openSettings

    static let title = "Add project…"

    var body: some View {
        Button(action: open) {
            switch style {
            case .icon:
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            case .text:
                Label(Self.title, systemImage: "plus")
                    .font(Typography.small.weight(.medium))
                    .foregroundStyle(Palette.accent)
            }
        }
        .buttonStyle(.plain)
        .help(Self.title)
        .accessibilityLabel(Self.title)
    }

    func open() {
        model.requestAddProjectSource()
        openSettings()
    }
}

/// The sidebar's quiet "N suggestions" beside its +, while the sources suggest anything:
/// opens Settings on Projects with the suggestions list focused (P1).
struct ProjectSuggestionsButton: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let count = model.projectSources.projectSuggestions.count
        if count > 0 {
            Button(action: open) {
                Text(verbatim: Self.title(count))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Projects the Studio suggests from your sources")
        }
    }

    static func title(_ count: Int) -> String {
        count == 1 ? "1 suggestion" : "\(count) suggestions"
    }

    func open() {
        model.requestProjectSuggestions()
        openSettings()
    }
}
