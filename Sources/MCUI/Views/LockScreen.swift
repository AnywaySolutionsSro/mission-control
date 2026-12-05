import SwiftUI

/// What the window shows while the app is locked: no session, command or project name,
/// only the way back in.
struct LockScreen: View {
    let lock: AppLock

    var body: some View {
        VStack(spacing: Metrics.lg) {
            Image(systemName: "lock.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .frame(width: 76, height: 76)
                .background(Palette.accentSoft, in: Circle())
                .overlay(Circle().strokeBorder(Palette.accent.opacity(0.3), lineWidth: 1))
            VStack(spacing: Metrics.xs + 2) {
                Text("Octopod is locked")
                    .font(Typography.headline)
                    .foregroundStyle(Palette.textPrimary)
                Text("Your sessions keep running on the Studio. Unlock to see them and to approve.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: unlock) {
                PillLabel(title: Self.buttonTitle(isAuthenticating: lock.isAuthenticating), symbol: "touchid", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .keyboardShortcut(.defaultAction)
            .disabled(lock.isAuthenticating)
            if lock.unlockFailed {
                SettingsNote(
                    symbol: "exclamationmark.triangle.fill",
                    text: "That didn’t work. Use Touch ID or your Mac’s password.",
                    color: Palette.warning
                )
            }
        }
        .padding(Metrics.xxl + Metrics.sm)
        .frame(width: 400)
        .background(Palette.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Backdrop(isWaiting: false) }
        // Touch ID is asked for at once, once per lock (`AppLock.lockScreenShown`).
        .task(id: lock.lockCount) { await lock.lockScreenShown() }
    }

    static func buttonTitle(isAuthenticating: Bool) -> String {
        isAuthenticating ? "Waiting for you…" : "Unlock"
    }

    func unlock() {
        Task { await lock.unlock() }
    }
}
