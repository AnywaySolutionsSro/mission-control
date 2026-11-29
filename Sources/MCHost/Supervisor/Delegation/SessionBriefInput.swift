import Foundation
import MCProtocol

/// The checks of a session brief the model asked for. Only the raw input is here: what a
/// `propose_session` call carries, before anything is known to be valid. A `SessionBrief`
/// cannot hold an unsafe mode, an unknown agent or an over-long prompt, so what is refused
/// has to be checked, and tested, in this form.
enum SessionBriefCheck {
    /// One brief as the model wrote it: every choice still a string, nothing checked.
    struct Input: Equatable, Sendable {
        var title: String
        var prompt: String
        var workflow: String
        var agent: String?
        var model: String?
        var effort: String?
        var mode: String
        var isolation: String?
        var stepId: String?

        init(
            title: String, prompt: String, workflow: String, agent: String? = nil, model: String? = nil, effort: String? = nil,
            mode: String, isolation: String? = nil, stepId: String? = nil
        ) {
            self.title = title
            self.prompt = prompt
            self.workflow = workflow
            self.agent = agent
            self.model = model
            self.effort = effort
            self.mode = mode
            self.isolation = isolation
            self.stepId = stepId
        }
    }
}
