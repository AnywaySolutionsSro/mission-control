import MCAccess
import MCHost
import MCProtocol
import SwiftUI

// MARK: - Security

/// The laptop: the app lock and its own SSH key. The Studio: authorizing a laptop's key
/// and the devices that have connected.
struct SecuritySettingsPage: View {
    let shell: AppShell

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(title: "Security", subtitle: "Who can reach your Studio, and who can use this app.")
            switch shell.role {
            case .client?:
                AppLockCard(lock: shell.lock)
                if let access = shell.access {
                    LaptopKeyCard(access: access, client: shell.clientConfig)
                }
            case .host?, .both?:
                if let access = shell.access, let paths = shell.hostPaths {
                    AuthorizeLaptopCard(access: access, paths: paths)
                    DevicesCard(access: access)
                }
                SettingsCard(title: "App lock") {
                    SettingsNote(symbol: "laptopcomputer", text: "The app lock is for the laptop. Turn it on in Settings there.")
                }
            case nil:
                SettingsCard(title: "Security") {
                    SettingsNote(symbol: "questionmark.circle", text: "Pick this Mac’s role in the main window first.")
                }
            }
        }
    }
}

// MARK: - App lock

/// Touch ID lock, its idle time and when approving asks again.
struct AppLockCard: View {
    let lock: AppLock

    var body: some View {
        SettingsCard(title: "App lock") {
            SettingsRow(
                title: "Lock with Touch ID",
                detail: "Locks when the app starts, when this Mac sleeps or wakes, and when it sits idle. Locked, nothing of your sessions shows. Your Mac’s password works too."
            ) {
                SettingsSwitch(isOn: Binding(get: { lock.isEnabled }, set: setEnabled))
            }
            SettingsRow(title: "Lock when idle for", detail: "No key or click in the app for this long.") {
                Picker("", selection: Binding(get: { lock.idleMinutes }, set: setIdle)) {
                    ForEach(LockPreferences.idleChoices, id: \.self) { minutes in
                        Text(verbatim: Self.idleTitle(minutes)).tag(minutes)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
            }
            .opacity(lock.isEnabled ? 1 : 0.55)
            SettingsRow(
                title: "Ask again before approving",
                detail: "Dangerous means a request the rules never allow on their own: pushes, deletes, secrets, anything outside the project."
            ) {
                Picker("", selection: Binding(get: { lock.approvalAuth }, set: setApproval)) {
                    ForEach(ApprovalAuth.allCases) { choice in
                        Text(verbatim: choice.title).tag(choice)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }
            SettingsNote(symbol: "lock.fill", text: "Changing these asks for Touch ID while the lock is on.")
        }
    }

    static func idleTitle(_ minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    func setEnabled(_ on: Bool) {
        Task { await lock.update(isEnabled: on) }
    }

    func setIdle(_ minutes: Int) {
        Task { await lock.update(idleMinutes: minutes) }
    }

    func setApproval(_ choice: ApprovalAuth) {
        Task { await lock.update(approvalAuth: choice) }
    }
}

// MARK: - Laptop: the setup assistant

/// The four steps that move the laptop from the user's own SSH key to the app's.
struct LaptopKeyCard: View {
    @Bindable var access: AccessSetup
    let client: ClientConfig?

    var body: some View {
        SettingsCard(title: "This app’s own SSH key") {
            SetupStep(number: 1, title: "Make a key only this app uses", isDone: access.appKey != nil) {
                if let key = access.appKey {
                    Fingerprint(text: key.fingerprint)
                    StepButton(title: "Copy Public Key", symbol: "doc.on.doc", action: copyKey)
                } else {
                    StepButton(title: "Create Key", symbol: "key.fill", action: generate)
                }
            }
            SetupStep(number: 2, title: "Pin your Studio", isDone: access.pinned != nil) {
                if let scanned = access.scanned {
                    Fingerprint(text: scanned.fingerprint)
                    SettingsNote(
                        symbol: "eye",
                        text: "Compare with the Studio before you confirm: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
                    )
                    HStack(spacing: Metrics.sm) {
                        StepButton(title: "It Matches", symbol: "checkmark", action: access.requestConfirmHostKey)
                        StepButton(title: "Discard", symbol: nil, action: access.discardScan)
                    }
                } else if let pinned = access.pinned {
                    Fingerprint(text: pinned.pattern + "  " + pinned.fingerprint)
                } else {
                    StepButton(title: "Fetch Host Key", symbol: "arrow.down.circle", action: scan)
                        .disabled(client == nil)
                }
            }
            SetupStep(number: 3, title: "Authorize the key on the Studio", isDone: false) {
                LineOptions(access: access)
                if let line = access.laptopLine(client: client) {
                    LineResult(access: access, line: line, canInstall: false)
                } else {
                    SettingsNote(symbol: "arrow.up", text: "Create the key first.")
                }
            }
            SetupStep(number: 4, title: "Connect with this key only", isDone: access.usesAppKey) {
                SettingsRow(
                    title: "Use only the app’s key",
                    detail: "ssh then offers no other key and no agent, and trusts only the pinned Studio. Applies from the next connection."
                ) {
                    SettingsSwitch(isOn: Binding(get: { access.usesAppKey }, set: access.requestUsesAppKey))
                        .disabled(!access.canUseAppKey)
                }
            }
            NoticeLine(notice: access.notice)
        }
    }

    func generate() {
        Task { await access.generateKey() }
    }

    /// The public half, for "Authorize a laptop" on the Studio.
    func copyKey() {
        guard let text = access.sharedKeyText else { return }
        access.copy(text)
    }

    func scan() {
        guard let client else { return }
        Task { await access.scanHost(client.host) }
    }
}

/// A numbered step with its state.
struct SetupStep<Content: View>: View {
    let number: Int
    let title: String
    let isDone: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.md) {
            Group {
                if isDone {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Palette.success)
                } else {
                    Text(verbatim: "\(number)")
                        .font(Typography.chip)
                        .foregroundStyle(Palette.accent)
                }
            }
            .frame(width: 24, height: 24)
            .background(isDone ? Palette.successSoft : Palette.accentSoft, in: Circle())
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text(verbatim: title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                    .frame(height: 24)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct StepButton: View {
    let title: String
    let symbol: String?
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            PillLabel(title: title, symbol: symbol, key: nil)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .fixedSize()
    }
}

/// A key fingerprint, selectable so it can be compared or copied.
struct Fingerprint: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(Typography.monoSmall)
            .foregroundStyle(Palette.textPrimary)
            .textSelection(.enabled)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

// MARK: - The authorized_keys line

/// Where the key works from and what it may do besides the control channel.
struct LineOptions: View {
    @Bindable var access: AccessSetup

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: "Allowed networks")
            SetupField(placeholder: "empty: any address", text: $access.sourcesText, mono: true)
            Text("The key works only from these addresses. The default is Tailscale; add your home network (for example 192.168.1.0/24) to connect on Wi-Fi without it.")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Live terminal view", isOn: $access.allowsTerminal)
                .toggleStyle(.checkbox)
                .font(Typography.body)
            Toggle("Port forwarding to the Studio’s own ports", isOn: $access.allowsForwarding)
                .toggleStyle(.checkbox)
                .font(Typography.body)
            if access.allowsForwarding {
                SettingsNote(
                    symbol: "exclamationmark.triangle.fill",
                    text: "ssh cannot limit forwarding to a range of ports: this opens every port on the Studio’s loopback to this key, databases and admin pages included.",
                    color: Palette.warning
                )
            }
        }
    }
}

/// The line itself with its actions, or why it cannot be made.
struct LineResult: View {
    let access: AccessSetup
    let line: Result<AuthorizedKeyLine, AccessError>
    /// On the Studio: offer "Install on This Mac".
    let canInstall: Bool

    private var well: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
    }

    var body: some View {
        switch line {
        case .success(let line):
            let actions = LineActions(access: access, line: line)
            Text(verbatim: line.text)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Metrics.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: well)
                .overlay(well.strokeBorder(Palette.stroke, lineWidth: 1))
            HStack(spacing: Metrics.sm) {
                if canInstall {
                    StepButton(title: "Install on This Mac", symbol: "square.and.arrow.down", action: actions.install)
                }
                StepButton(title: "Copy Line", symbol: "doc.on.doc", action: actions.copyLine)
                StepButton(title: "Copy Command", symbol: "terminal", action: actions.copyCommand)
            }
            if !canInstall {
                SettingsNote(
                    symbol: "desktopcomputer",
                    text: "On the Studio, paste the command into Terminal, or paste this Mac’s public key in Settings › Security there."
                )
            }
            if line.sources.isEmpty {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: "No networks listed: the key works from any address.", color: Palette.warning)
            }
        case .failure(let error):
            SettingsNote(symbol: "exclamationmark.triangle.fill", text: error.message, color: Palette.danger)
        }
    }
}

/// What the line's buttons do.
@MainActor
struct LineActions {
    let access: AccessSetup
    let line: AuthorizedKeyLine

    func install() { access.install(line) }
    func copyLine() { access.copy(line.text) }
    func copyCommand() { access.copy(line.appendCommand) }
}

struct NoticeLine: View {
    let notice: AccessSetup.Notice?

    var body: some View {
        if let notice {
            let shown = Self.describe(notice)
            SettingsNote(symbol: shown.symbol, text: shown.text, color: shown.color)
        }
    }

    static func describe(_ notice: AccessSetup.Notice) -> (symbol: String, text: String, color: Color) {
        switch notice {
        case .copied:
            ("doc.on.doc.fill", "Copied.", Palette.success)
        case .installed(.installed):
            ("checkmark.circle.fill", "Added to ~/.ssh/authorized_keys on this Mac.", Palette.success)
        case .installed(.replaced):
            ("checkmark.circle.fill", "Replaced this key’s earlier line. The old file was kept as a backup next to it.", Palette.success)
        case .installed(.alreadyInstalled):
            ("checkmark.circle.fill", "This exact line is already installed.", Palette.success)
        case .problem(let text):
            ("exclamationmark.triangle.fill", text, Palette.danger)
        }
    }
}

// MARK: - Studio

/// Turns the laptop's public key into its restricted line, and installs it on request.
struct AuthorizeLaptopCard: View {
    @Bindable var access: AccessSetup
    let paths: HostPaths

    var body: some View {
        SettingsCard(title: "Authorize a laptop") {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                SectionLabel(title: "The laptop’s public key")
                SetupField(placeholder: "ssh-ed25519 AAAA…", text: $access.pastedKey, mono: true)
                Text("From Settings › Security on the laptop. It may reach AI Mission Control with this key, and nothing else on this Mac.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LineOptions(access: access)
            if let line = access.studioLine(paths: paths) {
                LineResult(access: access, line: line, canInstall: true)
            }
            NoticeLine(notice: access.notice)
        }
    }
}

/// Every device that has connected through the relay, with how to cut it off.
struct DevicesCard: View {
    let access: AccessSetup

    var body: some View {
        SettingsCard(title: "Connected devices") {
            if access.devices.isEmpty {
                SettingsNote(symbol: "laptopcomputer.slash", text: "No device has connected with the app’s key yet.")
            }
            ForEach(access.devices) { device in
                DeviceRow(device: device)
            }
            HStack {
                Text("You are told on this Mac, on connected clients and on your phone the first time a new device connects.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Metrics.md)
                StepButton(title: "Refresh", symbol: "arrow.clockwise", action: reload)
            }
        }
        .onAppear(perform: reload)
    }

    func reload() {
        Task { await access.reloadDevices() }
    }
}

struct DeviceRow: View {
    let device: ClientDevice

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(spacing: Metrics.md) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.accent)
                Text(verbatim: device.address)
                    .font(Typography.mono)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Metrics.md)
                Text(verbatim: Self.summary(device))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            Fingerprint(text: device.keyFingerprint ?? "no key fingerprint")
            Text(verbatim: AccessSetup.revokeGuidance(for: device))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
    }

    static func summary(_ device: ClientDevice) -> String {
        let times = device.connections == 1 ? "1 connection" : "\(device.connections) connections"
        return times + " · last " + device.lastSeen.formatted(date: .abbreviated, time: .omitted)
    }
}
