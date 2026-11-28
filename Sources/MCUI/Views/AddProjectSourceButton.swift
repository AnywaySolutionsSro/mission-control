import SwiftUI

/// "Add project source…" wherever projects are listed (W4-ROOTS): opens Settings on
/// Projects with the add flow's path field focused.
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

    static let title = "Add project source…"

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
