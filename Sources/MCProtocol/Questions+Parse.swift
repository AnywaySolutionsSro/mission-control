import Foundation

/// Reading `AskUserQuestion` input, checking an answer, and writing the answer back in the
/// shape Claude Code reads (`updatedInput.answers`, verified live on Claude Code 2.1.332).
extension QuestionPrompt {
    /// The questions in Claude's tool input, or `nil` when it is not one this app can show
    /// in full: no `questions` array, or an entry without question text or an option without
    /// a label. Lenient otherwise: missing headers, descriptions and `multiSelect` default,
    /// unknown fields are ignored, and past four questions or options the rest is dropped.
    /// Every string becomes plain single-line text, bounded by `QuestionLimits`.
    public static func parse(toolInput: JSONValue) -> QuestionPrompt? {
        guard case .array(let raw)? = toolInput["questions"], !raw.isEmpty else { return nil }
        var items: [QuestionItem] = []
        for entry in raw.prefix(QuestionLimits.maxQuestions) {
            guard let item = parseItem(entry) else { return nil }
            items.append(item)
        }
        return QuestionPrompt(items: items)
    }

    private static func parseItem(_ entry: JSONValue) -> QuestionItem? {
        guard let rawQuestion = entry["question"]?.stringValue else { return nil }
        let question = TextSanitizer.plain(rawQuestion, maxLength: QuestionLimits.maxQuestion)
        guard !question.isEmpty else { return nil }
        let header = entry["header"]?.stringValue.map { TextSanitizer.plain($0, maxLength: QuestionLimits.maxHeader) }
        var options: [QuestionOption] = []
        if case .array(let rawOptions)? = entry["options"] {
            for rawOption in rawOptions.prefix(QuestionLimits.maxOptions) {
                guard let option = parseOption(rawOption) else { return nil }
                options.append(option)
            }
        }
        let multiSelect = entry["multiSelect"] == .bool(true)
        return QuestionItem(question: question, header: header ?? "", options: options, multiSelect: multiSelect)
    }

    private static func parseOption(_ raw: JSONValue) -> QuestionOption? {
        guard let rawLabel = raw["label"]?.stringValue else { return nil }
        let full = TextSanitizer.plain(rawLabel, maxLength: QuestionLimits.maxLabel)
        let (label, recommended) = splitRecommended(full)
        guard !label.isEmpty else { return nil }
        let description = raw["description"]?.stringValue
            .map { TextSanitizer.plain($0, maxLength: QuestionLimits.maxDescription) }
        return QuestionOption(
            label: label, description: description?.isEmpty == false ? description : nil, recommended: recommended)
    }

    /// "Turn it on (Recommended)" → ("Turn it on", true). The marker counts only at the end.
    static func splitRecommended(_ label: String) -> (String, Bool) {
        let marker = QuestionLimits.recommendedMarker
        guard label.lowercased().hasSuffix(marker.lowercased()) else { return (label, false) }
        let rest = label.dropLast(marker.count).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? (label, false) : (rest, true)
    }

    // MARK: Answers

    /// `answers` checked against these questions and tidied, or `nil` when they do not fit:
    /// one answer per question; picks that name real options, each once; a single-choice
    /// question gets exactly one pick or one typed answer, a multiple-choice one at least
    /// one of either. Typed text becomes plain single-line text (blank reads as none).
    public func validated(_ answers: [QuestionAnswer]) -> [QuestionAnswer]? {
        guard answers.count == items.count else { return nil }
        var tidy: [QuestionAnswer] = []
        for (item, answer) in zip(items, answers) {
            guard let checked = Self.validated(answer, for: item) else { return nil }
            tidy.append(checked)
        }
        return tidy
    }

    private static func validated(_ answer: QuestionAnswer, for item: QuestionItem) -> QuestionAnswer? {
        let picks = answer.selected
        guard Set(picks).count == picks.count, picks.allSatisfy({ item.options.indices.contains($0) }) else { return nil }
        // Typed text far beyond the cap is refused rather than silently cut.
        guard (answer.other?.count ?? 0) <= QuestionLimits.maxOther * 4 else { return nil }
        let other = answer.other.map { TextSanitizer.plain($0, maxLength: QuestionLimits.maxOther) }
        let typed = other?.isEmpty == false ? other : nil
        let count = picks.count + (typed == nil ? 0 : 1)
        guard item.multiSelect ? count >= 1 : count == 1 else { return nil }
        return QuestionAnswer(selected: picks.sorted(), other: typed)
    }

    /// What the user answered to question `index`, for display: the picked labels and the
    /// typed text, comma separated. `nil` when unanswered.
    public func answerText(at index: Int) -> String? {
        guard let answers, answers.indices.contains(index), items.indices.contains(index) else { return nil }
        let options = items[index].options
        let labels = answers[index].selected.compactMap { options.indices.contains($0) ? options[$0].label : nil }
        let parts = labels + [answers[index].other].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Claude's own tool input with the answers added, as the hook's `updatedInput`: every
    /// original field echoed unchanged plus `answers`, mapping each question's original text
    /// to the original labels picked (and the typed text), comma separated. `nil` when the
    /// raw input no longer matches these questions.
    public static func updatedInput(raw: JSONValue, answers: [QuestionAnswer]) -> JSONValue? {
        guard case .object(var fields) = raw, case .array(let questions)? = fields["questions"],
              answers.count <= questions.count, !answers.isEmpty
        else { return nil }
        var map: [String: JSONValue] = [:]
        for (index, answer) in answers.enumerated() {
            guard let text = questions[index]["question"]?.stringValue,
                  let value = rawAnswer(answer, options: questions[index]["options"])
            else { return nil }
            map[text] = .string(value)
        }
        fields["answers"] = .object(map)
        return .object(fields)
    }

    private static func rawAnswer(_ answer: QuestionAnswer, options: JSONValue?) -> String? {
        var raw: [JSONValue] = []
        if case .array(let list)? = options { raw = list }
        var parts: [String] = []
        for pick in answer.selected {
            guard raw.indices.contains(pick), let label = raw[pick]["label"]?.stringValue else { return nil }
            parts.append(label)
        }
        parts += [answer.other].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    // MARK: Text

    /// The question as plain lines, for places that show text only (an older client's card
    /// detail, notifications): "Header: question" and each option numbered.
    public var plainText: String {
        items.map { item in
            let title = item.header.isEmpty ? item.question : item.header + ": " + item.question
            let options = item.options.enumerated().map { index, option in
                let tag = option.recommended ? " (Recommended)" : ""
                let description = option.description.map { " — " + $0 } ?? ""
                return "  \(index + 1). " + option.label + tag + description
            }
            return ([title] + options).joined(separator: "\n")
        }
        .joined(separator: "\n")
    }
}
