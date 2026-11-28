import Foundation
import MCProtocol

/// The questions Claude asked (`AskUserQuestion`): each pending question decision keeps its
/// parsed prompt in `decision_questions`, and the user's answers join it when they answer.
extension Store {
    /// Appended to `Migrations.all`: a table of its own, so it never touches `decisions`
    /// (whose resolved rows are immutable) and can be created again harmlessly.
    static let questionsMigration = [
        """
        CREATE TABLE IF NOT EXISTS decision_questions (
            decision_id TEXT PRIMARY KEY NOT NULL,
            prompt TEXT NOT NULL
        ) STRICT
        """,
    ]

    /// Allows a pending question with the user's answers (in `question`), decided by the
    /// user, in one transaction. A decision that is no longer pending is returned unchanged;
    /// there being no such decision throws.
    public func answer(id: UUID, question: QuestionPrompt, at: Date) throws -> DecisionRecord {
        try queue.sync {
            try database.transaction {
                let current = try requireDecision(id)
                guard current.status == .pending else { return current }
                try database.execute(
                    "UPDATE decisions SET status = ?, decided_by = ?, decided_at = ? WHERE id = ?",
                    [
                        .text(DecisionStatus.allowed.rawValue), .text(Self.encode(DecidedBy.user)),
                        .real(at.timeIntervalSince1970), .text(id.uuidString),
                    ]
                )
                try database.execute(
                    "INSERT OR REPLACE INTO decision_questions (decision_id, prompt) VALUES (?, ?)",
                    [.text(id.uuidString), .text(try Self.encodeQuestion(question))]
                )
                return try requireDecision(id)
            }
        }
    }

    private func requireDecision(_ id: UUID) throws -> DecisionRecord {
        guard let found = try fetchDecisions(where: "id = ?", [.text(id.uuidString)]).first else {
            throw StoreError.invalid("no decision \(id.uuidString)")
        }
        return found
    }

    func insertQuestion(_ question: QuestionPrompt, for decision: UUID) throws {
        try database.execute(
            "INSERT INTO decision_questions (decision_id, prompt) VALUES (?, ?)",
            [.text(decision.uuidString), .text(try Self.encodeQuestion(question))]
        )
    }

    /// The prompts of decisions that were pruned.
    func deleteOrphanQuestions() throws {
        try database.execute("DELETE FROM decision_questions WHERE decision_id NOT IN (SELECT id FROM decisions)")
    }

    static func encodeQuestion(_ question: QuestionPrompt) throws -> String {
        String(decoding: try JSONEncoder().encode(question), as: UTF8.self)
    }

    /// A stored prompt that no longer decodes reads as none: the decision still shows.
    static func decodeQuestion(_ text: String) -> QuestionPrompt? {
        try? JSONDecoder().decode(QuestionPrompt.self, from: Data(text.utf8))
    }
}
