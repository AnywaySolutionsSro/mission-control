import Foundation
import MCProtocol

/// Rebuilds every derived list after the source of truth changes.
extension AppModel {
    /// - Parameter userInitiated: false when the change came from the host. If it
    ///   removed the card the user was looking at, decision keys settle briefly.
    func rebuild(userInitiated: Bool) {
        let focusedCard = focusedDecisionId
        sessions.sort(by: Self.sessionOrder)
        pending.sort { $0.createdAt < $1.createdAt }
        let previousRecords = sanitized.mapValues(\.record)
        sanitized = pending.reduce(into: [:]) { cache, record in
            cache[record.id] = sanitized[record.id].flatMap { $0.record == record ? $0 : nil }
                ?? SanitizedDecision(record)
        }
        let rows = sessions.map(SessionRowModel.init)
        let rowsById = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        allSessionRows = rows
        pendingCards = pending.compactMap { record in
            sanitized[record.id].map { Self.card($0, session: rowsById[record.sessionId]) }
        }
        // Opening a card covers what was shown then: a card that left, or whose record
        // changed, must be opened again.
        openedDetails = openedDetails.filter { id in
            pending.contains { $0.id == id && previousRecords[id] == $0 }
        }
        questionDrafts = questionDrafts.filter { sanitized[$0.key] != nil || inFlight[$0.key] != nil }
        formDrafts = keptFormDrafts()
        rebuildDecided()
        // A removed session stays selected while its ended conversation is shown.
        if let id = selection.sessionId, rowsById[id] == nil, endedSessions[id] == nil {
            selection.sessionId = nil
        }
        rebuildFiltered()
        endOrphanedReviewReply()
        rebuildProjects()
        if !userInitiated, settlesAfterHostChange(from: focusedCard) {
            settleUntil = clock().addingTimeInterval(Self.settleDuration)
        }
    }

    func rebuildFiltered() {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let previous = cards.map(\.id)
        cards = needle.isEmpty ? pendingCards : pendingCards.filter { $0.searchKey.contains(needle) }
        if cards.map(\.id) != previous {
            cardsVersion += 1
        }
        sessionRows = needle.isEmpty
            ? allSessionRows
            : allSessionRows.filter { ($0.name + " " + $0.projectName + " " + $0.task).lowercased().contains(needle) }
        sessionGroups = Dictionary(grouping: sessionRows, by: \.projectPath)
            .map { SessionGroup(id: $0.key, name: $0.value[0].projectName, sessions: $0.value) }
            .sorted { $0.name < $1.name }
        clampSelection(previous: previous)
        rebuildAttention()
    }

    /// Reuses each decided row while its record is unchanged. The feed lists only what was
    /// decided without the user (a rule, or the host on expiry); `decided` keeps every record.
    private func rebuildDecided() {
        let automatic = decided.filter { DecidedRowModel.isAutomatic($0.decidedBy) }
        decidedRowCache = automatic.reduce(into: [:]) { cache, record in
            let row = decidedRowCache[record.id].flatMap { $0.record == record ? $0.row : nil }
                ?? DecidedRowModel(record)
            cache[record.id] = (record, row)
        }
        decidedRows = automatic.compactMap { decidedRowCache[$0.id]?.row }
    }

    func rebuildProjects() {
        // A question in the conversation or an agent's trust question: both wait on the user.
        let waiting = Set(sessions.filter { $0.status == .waitingOnMe || $0.trustPrompt != nil }.map(\.projectPath))
        let rowsByProject = Dictionary(grouping: allSessionRows, by: \.projectPath)
        let scanned = projects.map { (CardText.plain($0.name, maxLength: Limits.name), $0.path) }
        // Sessions whose project the host did not list (or before it lists any) still appear.
        let stray = Set(sessions.map(\.projectPath))
            .subtracting(projects.map(\.path))
            .map { (CardText.projectName($0), $0) }
        sidebarProjects = (scanned + stray)
            .map { name, path in
                SidebarProject(
                    id: path, name: name, isWaiting: waiting.contains(path), sessions: rowsByProject[path] ?? []
                )
            }
            .sorted { $0.name < $1.name }
        projectChoices = projects.map {
            ProjectChoiceModel(
                id: $0.path,
                name: CardText.plain($0.name, maxLength: Limits.name),
                path: CardText.plain($0.path, maxLength: Limits.path),
                hasGit: $0.isGitRepository
            )
        }
    }

    /// Keeps the selected card valid: if its request is gone (decided, withdrawn), select the
    /// card now at its index. A request still pending but not listed (a search hides it, or
    /// it was picked on a supervisor's review card) stays selected, and the keys act on no
    /// card (`selectedCard`): a rebuild never moves the selection to another request.
    private func clampSelection(previous: [UUID]) {
        guard let id = selection.decisionId, !cards.contains(where: { $0.id == id }) else { return }
        guard !pendingCards.contains(where: { $0.id == id }) else { return }
        guard let oldIndex = previous.firstIndex(of: id), !cards.isEmpty else {
            selection.decisionId = nil
            return
        }
        selection.decisionId = cards[min(oldIndex, cards.count - 1)].id
    }

    private static func card(_ s: SanitizedDecision, session: SessionRowModel?) -> DecisionCardModel {
        let project = session?.projectName ?? "unknown"
        let name = session?.name ?? CardText.plain(s.record.sessionId, maxLength: Limits.name)
        return DecisionCardModel(
            id: s.record.id,
            sessionId: s.record.sessionId,
            headline: s.headline,
            summary: s.summary,
            toolLabel: s.toolLabel,
            detail: s.detail,
            inlineDetail: s.inlineDetail,
            fullDetail: s.fullDetail,
            needsFullView: s.needsFullView,
            hostTruncated: s.unapprovable,
            showsPrompt: s.record.toolName == "Bash",
            notes: s.notes,
            projectName: project,
            sessionName: name,
            createdAt: s.record.createdAt,
            question: s.question,
            decidedOnItsCard: s.record.plan != nil || s.record.form != nil,
            searchKey: [s.headline, s.summary, s.detail.text, project, name].joined(separator: " ").lowercased()
        )
    }

    private static func sessionOrder(_ a: SessionInfo, _ b: SessionInfo) -> Bool {
        let aWaiting = a.status == .waitingOnMe
        let bWaiting = b.status == .waitingOnMe
        if aWaiting != bWaiting { return aWaiting }
        if a.lastActivity != b.lastActivity {
            return aWaiting ? a.lastActivity < b.lastActivity : a.lastActivity > b.lastActivity
        }
        return a.id < b.id
    }
}
