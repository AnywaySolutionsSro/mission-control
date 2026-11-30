import MCProtocol
import SwiftUI

/// Settings › Supervisor › "Is it helping?" (assistant spec §11): the last seven days as the
/// Studio counted them from what it already keeps (`HelpingReport`). It asks when it appears
/// and on Refresh; nothing is recorded for it and nothing leaves the Mac.
struct SupervisorHelpingCard: View {
    let model: AppModel

    var body: some View {
        SettingsCard(title: "Is it helping?") {
            HStack {
                Text("Last 7 days")
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Metrics.md)
                Button(action: model.requestSupervisorHelping) {
                    PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
            if let report = model.supervisorHelping {
                SupervisorHelpingView(report: report)
            } else {
                SettingsNote(symbol: "chart.bar", text: HelpingWords.waiting)
            }
            SettingsNote(symbol: "lock", text: HelpingWords.privacy)
        }
        .onAppear(perform: model.requestSupervisorHelping)
    }
}

/// The report's lines: the cards per kind, then the feed, the board, reviews and spend.
struct SupervisorHelpingView: View {
    let report: HelpingReport

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if report.cards.isEmpty {
                SettingsNote(symbol: "rectangle.stack", text: HelpingWords.noCards)
            }
            ForEach(Array(report.cards.prefix(CardKind.allCases.count).enumerated()), id: \.offset) { row in
                HelpingLine(
                    title: HelpingWords.title(row.element.kind), value: HelpingWords.cards(row.element),
                    flagged: report.underused.contains(row.element.kind))
            }
            HelpingLine(title: "Suggestions feed", value: HelpingWords.feed(report))
            HelpingLine(title: "Board steps done", value: String(report.stepsDone))
            HelpingLine(title: "Review after a session finished", value: HelpingWords.review(report))
            HelpingLine(title: "Supervisor turns", value: HelpingWords.spend(report))
            if !report.underused.isEmpty {
                SettingsNote(symbol: "arrow.down.right", text: HelpingWords.underused(report.underused), color: Palette.warning)
            }
        }
    }
}

struct HelpingLine: View {
    let title: String
    let value: String
    var flagged = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(verbatim: title)
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(flagged ? Palette.warning : Palette.textPrimary)
            Spacer(minLength: Metrics.md)
            Text(verbatim: value)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// The card's words, built from numbers and kinds only.
enum HelpingWords {
    static let waiting = "Counting what the Supervisor did…"
    static let noCards = "No cards were shown."
    static let privacy = "Counted on the Studio from what it already keeps. Nothing is sent anywhere."

    static func title(_ kind: CardKind) -> String {
        switch kind {
        case .savePlan: "Plans"
        case .startBrief: "Sessions"
        case .startBriefs: "Batches of sessions"
        case .saveNote: "Notes"
        case .retireNote: "Notes to retire"
        case .giveGrant: "Grants"
        case .replyToSession: "Messages to sessions"
        case .sessionControl: "Session controls"
        case .unknown: "Other cards"
        }
    }

    static func cards(_ cards: HelpingReport.Cards) -> String {
        let share = cards.acceptance.map { " (\(Int(($0 * 100).rounded()))%)" } ?? ""
        return "\(cards.accepted) of \(cards.shown) accepted\(share) · \(cards.dismissed) dismissed · \(cards.left) left"
    }

    static func feed(_ report: HelpingReport) -> String {
        "\(report.feedShown) new · \(report.feedPutAway) dismissed or snoozed"
    }

    static func review(_ report: HelpingReport) -> String {
        guard let latency = report.reviewLatency else { return "none reviewed" }
        let sessions = report.reviewsCounted == 1 ? "1 session" : "\(report.reviewsCounted) sessions"
        return "median \(duration(latency)) over \(sessions)"
    }

    static func spend(_ report: HelpingReport) -> String {
        "\(report.turns) · " + String(format: "$%.2f", report.dollars)
    }

    static func underused(_ kinds: [CardKind]) -> String {
        "Offered less: " + kinds.prefix(CardKind.allCases.count).map { title($0).lowercased() }.joined(separator: ", ")
            + ". You accepted under 30% of them over two weeks, so the Supervisor proposes them only when asked or clearly needed."
    }

    /// Whole minutes under two hours, else hours with one decimal.
    static func duration(_ seconds: Double) -> String {
        seconds < 7_200 ? "\(Int((seconds / 60).rounded())) min" : String(format: "%.1f h", seconds / 3_600)
    }
}
