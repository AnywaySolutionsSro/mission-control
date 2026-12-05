import MCHost
import MCProtocol
import SwiftUI

// MARK: - Supervisor

/// The project supervisor: its switch, the API key it alone uses, and its monthly limits.
/// Everything here is the host's: on a laptop the page only says so. Its suggestions'
/// notifications and mutes are on every Mac.
struct SupervisorSettingsPage: View {
    let host: HostSettings?
    let key: SupervisorKeySettings?
    let budget: SupervisorBudget?
    var model: AppModel?
    var notices: SuggestionNoticeSettings?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(
                title: "Supervisor",
                subtitle: "Reads your projects and suggests what to do next, paid from your API credit."
            )
            if let host, let key {
                HostSettingsGate(host: host) { draft in
                    SupervisorSwitchCard(enabled: draft.supervisor.enabled, scheduledIdeas: draft.supervisor.scheduledIdeas)
                    SupervisorBriefingsCard(briefings: draft.supervisor.briefings)
                    SupervisorBrainCard()
                    SupervisorSpendCard(budget: budget)
                    SupervisorKeyCard(key: key)
                    SupervisorLimitsCard(limits: draft.supervisor)
                    SupervisorGrantsCard(model: model, enabled: draft.supervisor.grantsEnabled)
                }
                .onAppear(perform: key.load)
            } else {
                SettingsCard(title: "Supervisor") {
                    SettingsNote(
                        symbol: "desktopcomputer",
                        text: "The supervisor and its API key are configured on the Studio. Change them in Settings there."
                    )
                }
                SupervisorSpendCard(budget: budget)
                if let model, model.hostFeatures.contains(.grants) {
                    SupervisorGrantsCard(model: model)
                }
            }
            if let model, model.hostServesHelping {
                SupervisorHelpingCard(model: model)
            }
            if let model, let notices {
                SuggestionSettingsCard(model: model, notices: notices)
            }
        }
    }
}

/// Suggestions: the urgent-notification switch (this Mac's), and every "Don't suggest this
/// again", each with its undo (the Studio's, the same on every Mac).
struct SuggestionSettingsCard: View {
    let model: AppModel
    @Bindable var notices: SuggestionNoticeSettings

    var body: some View {
        SettingsCard(title: "Suggestions") {
            SettingsRow(
                title: "Notify me of urgent suggestions",
                detail: "A security update for macOS, or the disk nearly full: at most once for each, and once a day for each kind. Everything else waits quietly on Home."
            ) {
                SettingsSwitch(isOn: $notices.isOn)
            }
            let mutes = model.suggestions.muteRows
            if mutes.isEmpty {
                SettingsNote(symbol: "speaker.wave.2", text: "Nothing muted. “Don’t suggest this again” on a suggestion lists it here.")
            }
            ForEach(mutes) { mute in
                SuggestionMuteLine(model: model, row: mute)
            }
        }
    }
}

/// One mute and its undo.
struct SuggestionMuteLine: View {
    let model: AppModel
    let row: SuggestionMuteRow

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "speaker.slash")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 18)
            Text(verbatim: row.title)
                .font(Typography.body)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Metrics.md)
            Button(action: unmute) {
                PillLabel(title: "Suggest Again", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(model.connection != .connected)
        }
    }

    func unmute() {
        model.unmuteSuggestions(row.mute)
    }
}

struct SupervisorSwitchCard: View {
    @Binding var enabled: Bool
    @Binding var scheduledIdeas: Bool

    var body: some View {
        SettingsCard(title: "Switch") {
            SettingsRow(
                title: "Run the supervisor",
                detail: "Only the supervisor uses the API key below, and only up to the monthly cap. Work sessions never use it."
            ) {
                SettingsSwitch(isOn: $enabled)
            }
            SettingsRow(
                title: "Suggest ideas on a schedule",
                detail: "At most once a day for each active project that changed, on the cheaper model, up to $1.50 a day. Never past the warning."
            ) {
                SettingsSwitch(isOn: $scheduledIdeas)
            }
        }
    }
}

/// The daily and weekly briefings: the switch (on by default), the hour from which the day's
/// briefing may start, and the weekday of the weekly one.
struct SupervisorBriefingsCard: View {
    @Binding var briefings: BriefingConfig

    /// The calendar's weekdays by number (1 is Sunday), as the stepper shows them.
    static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    var body: some View {
        SettingsCard(title: "Briefings") {
            SettingsRow(
                title: "Write a daily briefing",
                detail: "One quiet item on Home, the first time Octopod is open after the hour below: what finished, what waits on you, what is stuck and what is next. Up to $0.50 a day, within the $1.50 a day shared with scheduled ideas. Never past the warning."
            ) {
                SettingsSwitch(isOn: $briefings.enabled)
            }
            SettingsRow(title: "From", detail: "The hour of the day the briefing may start.") {
                StepperValue(text: Self.hour(briefings.dailyHour)) {
                    Stepper("", value: $briefings.dailyHour, in: BriefingConfig.hours)
                }
            }
            SettingsRow(title: "Weekly on", detail: "That day's briefing covers the whole week instead.") {
                StepperValue(text: Self.weekday(briefings.weeklyDay)) {
                    Stepper("", value: $briefings.weeklyDay, in: BriefingConfig.weekdays)
                }
            }
        }
    }

    /// "08:00".
    static func hour(_ hour: Int) -> String {
        String(format: "%02d:00", hour)
    }

    /// The weekday's name; "Day n" for a number no weekday has.
    static func weekday(_ day: Int) -> String {
        BriefingConfig.weekdays.contains(day) ? weekdays[day - 1] : "Day \(day)"
    }
}

/// A value and its stepper, as the billing day shows them.
struct StepperValue<Control: View>: View {
    let text: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: Metrics.md) {
            Text(verbatim: text)
                .font(Typography.numeric)
                .foregroundStyle(Palette.textPrimary)
                .frame(width: 96, alignment: .trailing)
            control
                .labelsHidden()
        }
    }
}

/// The key: stored or not, a secure field to store (or replace) one, and Remove.
struct SupervisorKeyCard: View {
    @Bindable var key: SupervisorKeySettings

    var body: some View {
        SettingsCard(title: "Anthropic API key") {
            if let hint = key.hint {
                StoredKeyRow(key: key, hint: hint)
            } else {
                SettingsNote(symbol: "key", text: "No key stored. The supervisor does nothing without one.")
            }
            HStack(spacing: Metrics.sm) {
                SecureField(key.hint == nil ? "sk-ant-…" : "Paste a new key to replace it", text: $key.input)
                    .textFieldStyle(.plain)
                    .font(Typography.monoSmall)
                    .autocorrectionDisabled()
                    .onSubmit(key.save)
                    .padding(.horizontal, Metrics.md)
                    .frame(height: Metrics.controlHeight + 4)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                            .strokeBorder(Palette.stroke, lineWidth: 1)
                    )
                Button(action: key.save) {
                    PillLabel(title: "Save Key", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .disabled(!key.canSave)
            }
            if let problem = key.problem {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: problem, color: Palette.danger)
            }
            SettingsNote(
                symbol: "lock.fill",
                text: "Kept in this Mac’s Keychain (this device only, never synced). It never leaves the Studio, and only its last four characters are shown.",
                color: Palette.textTertiary
            )
        }
    }
}

/// "Key stored · ending …XXXX", with Remove asked twice.
struct StoredKeyRow: View {
    let key: SupervisorKeySettings
    let hint: String

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "key.fill")
                .font(.system(size: 13))
                .foregroundStyle(Palette.success)
            Text(verbatim: key.confirmingRemoval ? "Remove the key? The supervisor stops until you store a new one." : "Key stored · ending …\(hint)")
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Metrics.md)
            if key.confirmingRemoval {
                Button(action: key.cancelRemoval) {
                    PillLabel(title: "Cancel", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
                Button(action: key.remove) {
                    PillLabel(title: "Remove", symbol: "trash", key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
                .fixedSize()
            } else {
                Button(action: key.askToRemove) {
                    PillLabel(title: "Remove Key…", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 44)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

/// The cap, warning, hard stop and billing day, and the Console backstop.
struct SupervisorLimitsCard: View {
    @Binding var limits: SupervisorConfig

    var body: some View {
        SettingsCard(title: "Monthly limits") {
            SettingsRow(title: "Monthly cap", detail: "The API credit for one billing period.") {
                DollarField(amount: $limits.monthlyCapUSD)
            }
            SettingsRow(title: "Warn at", detail: "Past this, the state turns Limited (amber): the hard stop is near. Work you ask for still runs.") {
                DollarField(amount: $limits.warnUSD)
            }
            SettingsRow(title: "Hard stop at", detail: "Past this, nothing runs until the next period.") {
                DollarField(amount: $limits.hardStopUSD)
            }
            SettingsRow(title: "Billing day", detail: "The day of the month your credit resets.") {
                HStack(spacing: Metrics.md) {
                    Text(verbatim: "Day \(limits.billingDay)")
                        .font(Typography.numeric)
                        .foregroundStyle(Palette.textPrimary)
                        .frame(width: 56, alignment: .trailing)
                    Stepper("", value: $limits.billingDay, in: SupervisorConfig.billingDays)
                        .labelsHidden()
                }
            }
            VStack(alignment: .leading, spacing: Metrics.xs) {
                SettingsNote(
                    symbol: "exclamationmark.shield.fill",
                    text: "Set a matching spend limit in the Anthropic Console as a hard backstop:",
                    color: Palette.warning
                )
                Text(verbatim: SupervisorKeySettings.consoleURL)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .textSelection(.enabled)
                    .padding(.leading, Metrics.lg + 2)
            }
        }
    }
}

/// A dollar amount in a small well.
struct DollarField: View {
    @Binding var amount: Double

    var body: some View {
        HStack(spacing: Metrics.xxs) {
            Text(verbatim: "$")
                .foregroundStyle(Palette.textTertiary)
            TextField("", value: $amount, format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
        }
        .font(Typography.numeric)
        .padding(.horizontal, Metrics.md)
        .frame(width: 110, height: Metrics.controlHeight + 2)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

/// What the host last reported: this period's spend and the supervisor's state.
struct SupervisorSpendCard: View {
    let budget: SupervisorBudget?
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        SettingsCard(title: "This period") {
            if let budget {
                let state = Self.state(budget.state)
                HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                    Text(verbatim: Self.spend(budget))
                        .font(Typography.title)
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: state.title)
                        .font(Typography.small.weight(.semibold))
                        .foregroundStyle(state.color)
                        .padding(.horizontal, Metrics.sm)
                        .padding(.vertical, Metrics.xxs)
                        .background(state.color.opacity(0.14), in: Capsule())
                    Spacer(minLength: Metrics.md)
                    Text(verbatim: Self.period(budget, locale: locale, timeZone: timeZone))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                }
                if let today = Self.today(budget) {
                    SettingsNote(symbol: "clock", text: today)
                }
                if let reason = budget.reason {
                    SettingsNote(symbol: "info.circle", text: CardText.plain(reason, maxLength: 200))
                }
            } else {
                SettingsNote(symbol: "chart.bar", text: "No runs yet.")
            }
        }
    }

    static func spend(_ budget: SupervisorBudget) -> String {
        String(format: "$%.2f of $%.2f", budget.spentUSD, budget.monthlyCapUSD)
    }

    static func period(_ budget: SupervisorBudget, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: timeZone)
        style.calendar = Calendar(identifier: .gregorian)
        return "\(budget.periodStart.formatted(style)) – \(budget.periodEnd.formatted(style))"
    }

    static func state(_ state: SupervisorBudget.State) -> (title: String, color: Color) {
        switch state {
        case .notConfigured: ("Not configured", Palette.textSecondary)
        case .active: ("Active", Palette.success)
        case .limited: ("Limited", Palette.warning)
        case .stopped: ("Stopped", Palette.danger)
        }
    }
}
