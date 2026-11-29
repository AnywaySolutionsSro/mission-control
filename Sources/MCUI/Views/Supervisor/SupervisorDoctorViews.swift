import MCProtocol
import SwiftUI

/// The panel's Doctor switch (⇧⌘J): a compact toggle beside the context chip. On, messages go to the
/// doctor (`AppModel.setSupervisorDoctor`) and the note below replaces the context chip.
struct SupervisorDoctorSwitch: View {
    let model: AppModel

    var body: some View {
        let isOn = model.supervisorPanel.isDoctor
        Button(action: toggle) {
            Image(systemName: "stethoscope")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? Palette.accent : Palette.textTertiary)
                .frame(width: 24, height: 22)
                .background(isOn ? Palette.accentSoft : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(SupervisorDoctorNote.help)
        .accessibilityLabel("Doctor")
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    func toggle() {
        model.setSupervisorDoctor(!model.supervisorPanel.isDoctor)
    }
}

/// In Doctor mode, in place of the context chip: what the doctor looks at, and the most one
/// question may cost (`SupervisorContext.doctorRunCapUSD`, the host's cap of a doctor run).
struct SupervisorDoctorNote: View {
    static let cap = "At most " + DashboardFormat.dollars(SupervisorContext.doctorRunCapUSD) + " a question."
    static let help = "Doctor (⇧⌘J): ask why Claude Code or Codex misbehaves on the Studio. " + cap

    let project: String?

    var body: some View {
        Label {
            Text(verbatim: Self.text(project: project))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "stethoscope")
        }
        .font(Typography.small.weight(.semibold))
        .foregroundStyle(Palette.accent)
        .padding(.horizontal, Metrics.sm + 2)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    static func text(project: String?) -> String {
        let scope = project.map { ", and " + SupervisorText.line($0, maxLength: SupervisorText.Limits.title) } ?? ""
        return "Doctor: Claude Code and Codex setup on the Studio\(scope). " + cap
    }
}
