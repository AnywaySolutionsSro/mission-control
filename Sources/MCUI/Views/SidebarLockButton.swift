import SwiftUI

/// "Lock Octopod", always at hand above the pin: a lock icon in the rail, the icon and its
/// label in the full sidebar. The sidebar shows it only while the app lock is offered
/// (`AppModel.canLockApp`). Locking hides everything at once and asks for nothing until the
/// owner clicks Unlock or comes back to the app.
struct SidebarLockButton: View {
    let model: AppModel
    let isExpanded: Bool

    /// The tooltip, with the key from the shortcut table.
    static let help = "Lock Octopod" + ShortcutCatalog.helpSuffix(ShortcutCatalog.hint(for: .lockApp))

    var body: some View {
        Button(action: lock) {
            HStack(spacing: Metrics.md) {
                Image(systemName: "lock")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: Metrics.sidebarIconWidth)
                    .foregroundStyle(SidebarInk(rest: Palette.textTertiary))
                Text(verbatim: "Lock Octopod")
                    .font(Typography.small)
                    .foregroundStyle(SidebarInk(rest: Palette.textTertiary))
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(isExpanded ? 1 : 0)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 30)
        }
        .buttonStyle(SidebarHoverStyle(target: .lock, highlight: .row(isSelected: false, isExpanded: isExpanded)))
        .help(Self.help)
        .accessibilityLabel(Text(verbatim: "Lock Octopod"))
    }

    func lock() {
        model.lockApp()
    }
}
