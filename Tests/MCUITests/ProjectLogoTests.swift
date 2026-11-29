import AppKit
import MCHost
import MCProtocol
import SwiftUI
import Testing
import UserNotifications
@testable import MCUI

/// Logos made in memory, and models that hold some.
@MainActor
enum LogoFixtures {
    typealias F = ProjectFixtures

    /// A flat mark: a filled square with a lighter bar, in a colour chosen by `seed`.
    static func png(seed: Int = 1, size: Int = 128) -> Data {
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let shades: [(CGFloat, CGFloat, CGFloat)] = [(0.12, 0.35, 0.85), (0.10, 0.10, 0.12), (0.80, 0.82, 0.86), (0.25, 0.27, 0.30)]
        let shade = shades[seed % shades.count]
        context.setFillColor(red: shade.0, green: shade.1, blue: shade.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.85)
        context.fill(CGRect(x: size / 4, y: size / 4 + seed % 3 * 8, width: size / 2, height: size / 6))
        return LogoRasterizer.png(of: context.makeImage()!)
    }

    static func logo(_ path: String, seed: Int = 1) -> ProjectLogo {
        let png = png(seed: seed)
        return ProjectLogo(projectPath: path, hash: LogoRasterizer.hash(of: png), png: png)
    }

    static func candidate(_ path: String, seed: Int) -> ProjectLogoCandidate {
        ProjectLogoCandidate(relativePath: path, thumbnail: png(seed: seed, size: 96))
    }

    static let candidates = [
        candidate("App/Assets.xcassets/AppIcon.appiconset/icon-512.png", seed: 0),
        candidate("docs/logo.png", seed: 1),
        candidate("public/favicon.png", seed: 2),
        candidate("art/mark.png", seed: 3),
    ]

    /// Gives `paths` logos in `model`, as the host would: listed with a hash, then fetched.
    static func give(_ model: AppModel, logosTo paths: [String]) {
        let logos = Dictionary(uniqueKeysWithValues: paths.enumerated().map { ($1, logo($1, seed: $0)) })
        model.apply(.projects(Fixtures.projects.map { ProjectInfo(name: $0.name, path: $0.path, logoHash: logos[$0.path]?.hash) }))
        logos.values.forEach { model.apply(.projectLogo($0)) }
    }

    static func proposal(_ n: Int, _ action: ThreadAction, body: String = "Here you go.") -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(300 + n), projectPath: F.path, role: .supervisor, body: body, at: Fixtures.ago(60), ideaId: nil,
            action: action)
    }
}

/// The client's logo store and the page's logo intents.
@MainActor
struct ProjectLogoModelTests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func makeModel(page: Bool = true) -> AppModel {
        let model = page ? Models.projectPage() : Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    func listed(_ logo: ProjectLogo?) -> ServerMessage {
        .projects([ProjectInfo(name: "mission-control", path: F.path, logoHash: logo?.hash), ProjectInfo(name: "atelier", path: F.other)])
    }

    // MARK: Fetching and checking

    @Test func aListedLogoIsFetchedOnceCheckedAndKeptByItsHash() throws {
        let model = makeModel(page: false)
        let logo = LogoFixtures.logo(F.path)
        #expect(model.logos.image(for: F.path) == nil && !model.logos.hasLogo(F.path))
        model.apply(listed(logo))
        model.apply(listed(logo))
        #expect(sent.all == [.fetchProjectLogo(projectPath: F.path)])
        #expect(model.logos.hasLogo(F.path) && model.logos.image(for: F.path) == nil)
        model.apply(.projectLogo(logo))
        #expect(model.logos.image(for: F.path)?.width == 128)
        #expect(model.logos.image(for: F.other) == nil)
        // Listed again, or after a reconnect: held already, so not asked for again.
        model.apply(listed(logo))
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(sent.all == [.fetchProjectLogo(projectPath: F.path)])
        // The host cleared it.
        model.apply(listed(nil))
        #expect(!model.logos.hasLogo(F.path) && model.logos.image(for: F.path) == nil)
    }

    /// Review round 2, N2: forty projects must not put forty logos on the link at once. A
    /// few are asked for; each answer lets the next one go.
    @Test func logosAreFetchedAFewAtATime() {
        let model = makeModel(page: false)
        let logos = (0..<10).map { LogoFixtures.logo(String(format: "/p/%02d", $0), seed: $0 + 1) }
        model.apply(.projects(logos.map { ProjectInfo(name: "p", path: $0.projectPath, logoHash: $0.hash) }))
        #expect(ProjectLogos.batch == 4)
        #expect(sent.all == logos.prefix(4).map { .fetchProjectLogo(projectPath: $0.projectPath) })
        #expect(model.logos.inFlight.count == 4)
        model.apply(.projectLogo(logos[0]))
        model.apply(.projectLogo(logos[1]))
        #expect(sent.all == logos.prefix(6).map { .fetchProjectLogo(projectPath: $0.projectPath) })
        for logo in logos { model.apply(.projectLogo(logo)) }
        #expect(sent.all == logos.map { .fetchProjectLogo(projectPath: $0.projectPath) })
        #expect(model.logos.inFlight.isEmpty)
        #expect(logos.allSatisfy { model.logos.image(for: $0.projectPath) != nil })
    }

    /// Review round 3, M3: never more than four out, whatever arrives meanwhile. A new
    /// list does not free places whose fetches are still out.
    @Test func aNewListNeverPutsMoreThanFourFetchesOut() {
        let model = makeModel(page: false)
        let logos = (0..<10).map { LogoFixtures.logo(String(format: "/p/%02d", $0), seed: $0 + 1) }
        let list = ServerMessage.projects(logos.map { ProjectInfo(name: "p", path: $0.projectPath, logoHash: $0.hash) })
        for _ in 1...5 { model.apply(list) }
        #expect(sent.all.count == 4)
        #expect(model.logos.inFlight == logos.prefix(4).map(\.projectPath))
        model.apply(.projectLogo(logos[2]))
        model.apply(list)
        #expect(sent.all.count == 5)
        #expect(model.logos.inFlight.count == 4)
    }

    /// M3: an answer that is no logo frees its place too. "No logo" names no project, so it
    /// is taken for the oldest fetch out; a logo that does not check out frees its own. Both
    /// are asked for again only after the next list, and neither raises a toast.
    @Test func anErrorOrABadLogoFreesItsPlaceAndIsRetriedAfterTheNextList() {
        let model = makeModel(page: false)
        let logos = (0..<6).map { LogoFixtures.logo(String(format: "/p/%02d", $0), seed: $0 + 1) }
        let list = ServerMessage.projects(logos.map { ProjectInfo(name: "p", path: $0.projectPath, logoHash: $0.hash) })
        func fetches(_ indices: [Int]) -> [ClientMessage] { indices.map { .fetchProjectLogo(projectPath: logos[$0].projectPath) } }
        model.apply(list)
        #expect(sent.all == fetches([0, 1, 2, 3]))

        model.apply(.error(ProjectLogos.noLogoError))
        #expect(model.toast == nil)
        #expect(sent.all == fetches([0, 1, 2, 3, 4]))
        // The bytes do not match the hash: not shown, place freed.
        model.apply(.projectLogo(ProjectLogo(projectPath: logos[1].projectPath, hash: logos[1].hash, png: logos[0].png)))
        #expect(model.logos.image(for: logos[1].projectPath) == nil)
        #expect(sent.all == fetches([0, 1, 2, 3, 4, 5]))
        #expect(model.logos.inFlight == [2, 3, 4, 5].map { logos[$0].projectPath })
        #expect(model.logos.failed == [logos[0].hash, logos[1].hash])

        // Not asked for again while nothing changes; the next list is a new chance, within
        // the four places.
        for index in 2...5 { model.apply(.projectLogo(logos[index])) }
        #expect(sent.all.count == 6)
        model.apply(list)
        #expect(sent.all == fetches([0, 1, 2, 3, 4, 5, 0, 1]))
        #expect(model.logos.failed.isEmpty)

        // A current host names the project: that fetch's place is freed, not the oldest.
        model.apply(.error(ProjectLogos.noLogoError + ": " + logos[1].projectPath))
        #expect(model.logos.inFlight == [logos[0].projectPath])
        #expect(model.logos.failed == [logos[1].hash])
        #expect(model.toast == nil)
        // Named for a project with no fetch out, it is an ordinary error.
        model.apply(.error(ProjectLogos.noLogoError + ": /elsewhere"))
        #expect(model.toast != nil)
        model.dismissToast()
        model.apply(.projectLogo(logos[0]))
        model.apply(list)

        // The same error with no fetch out is an ordinary error.
        model.apply(.projectLogo(logos[1]))
        #expect(model.logos.inFlight.isEmpty)
        model.apply(.error(ProjectLogos.noLogoError))
        #expect(model.toast != nil)
        // A logo for a project that is not listed frees nothing and fails nothing.
        model.apply(.projectLogo(ProjectLogo(projectPath: "/elsewhere", hash: "x", png: Data())))
        #expect(model.logos.failed.isEmpty)
    }

    /// "unknown project" and "too many requests" name nothing and may answer a fetch: the
    /// oldest fetch's place is freed so the batch never stalls, and the error is still shown.
    @Test(arguments: ["unknown project", "too many requests"])
    func anUnnamedRefusalFreesTheOldestPlaceAndIsStillShown(_ text: String) {
        let model = makeModel(page: false)
        let logos = (0..<6).map { LogoFixtures.logo(String(format: "/p/%02d", $0), seed: $0 + 1) }
        model.apply(.projects(logos.map { ProjectInfo(name: "p", path: $0.projectPath, logoHash: $0.hash) }))
        #expect(model.logos.inFlight == logos.prefix(4).map(\.projectPath))
        model.apply(.error(text))
        #expect(model.toast != nil)
        #expect(model.logos.inFlight == logos[1...4].map(\.projectPath))
        #expect(model.logos.failed == [logos[0].hash])
        #expect(sent.all.count == 5)
        // With no fetch out it is only an error.
        for logo in logos[1...] { model.apply(.projectLogo(logo)) }
        model.apply(.error(text))
        #expect(model.logos.inFlight.isEmpty)
        #expect(model.logos.failed == [logos[0].hash])
    }

    @Test func aLogoThatDoesNotCheckOutIsNotShown() {
        let model = makeModel(page: false)
        let logo = LogoFixtures.logo(F.path)
        model.apply(listed(logo))
        // Other bytes than the hash names, and bytes that are no PNG.
        model.apply(.projectLogo(ProjectLogo(projectPath: F.path, hash: logo.hash, png: LogoFixtures.png(seed: 2))))
        #expect(model.logos.image(for: F.path) == nil)
        let junk = Data("not a png".utf8)
        model.apply(listed(ProjectLogo(projectPath: F.path, hash: LogoRasterizer.hash(of: junk), png: junk)))
        model.apply(.projectLogo(ProjectLogo(projectPath: F.path, hash: LogoRasterizer.hash(of: junk), png: junk)))
        #expect(model.logos.image(for: F.path) == nil)
        #expect(model.logos.images.isEmpty)
    }

    @Test func anUnansweredFetchIsRepeatedOnANewLink() {
        let model = makeModel(page: false)
        let logo = LogoFixtures.logo(F.path)
        model.apply(listed(logo))
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(sent.all == [.fetchProjectLogo(projectPath: F.path), .fetchProjectLogo(projectPath: F.path)])
        #expect(model.logos.requested == [logo.hash])
    }

    @Test func onlyTheLatestLogosAreKept() {
        let model = makeModel(page: false)
        model.logos.cacheLimit = 2
        let logos = (0..<3).map { LogoFixtures.logo("/p/\($0)", seed: $0) }
        logos.forEach { model.apply(.projectLogo($0)) }
        model.apply(.projectLogo(logos[1]))
        #expect(Set(model.logos.images.keys) == [logos[1].hash, logos[2].hash])
    }

    // MARK: Find a logo

    @Test func findingShowsCandidatesAndAPickSetsOne() throws {
        let model = makeModel()
        #expect(model.canChangeLogo)
        ProjectLogoCard(model: model, page: model.projectPage!).find()
        #expect(sent.all == [.findProjectLogos(projectPath: F.path)])
        #expect(model.logos.search == LogoSearch(projectPath: F.path, choices: nil))
        // Another project's answer, and thumbnails that are not small PNGs, are dropped.
        model.apply(.projectLogoCandidates(projectPath: F.other, items: LogoFixtures.candidates))
        #expect(model.logos.search?.choices == nil)
        let bad = ProjectLogoCandidate(relativePath: "evil.png", thumbnail: Data("<svg/>".utf8))
        model.apply(.projectLogoCandidates(projectPath: F.path, items: LogoFixtures.candidates + [bad]))
        let choices = try #require(model.logos.search?.choices)
        #expect(choices.map(\.id) == LogoFixtures.candidates.map(\.relativePath))
        #expect(choices[1].label == "docs/logo.png" && choices[1].image.width == 96)

        // A tile that is not among the choices sets nothing.
        let stranger = try #require(LogoChoiceModel(LogoFixtures.candidate("elsewhere.png", seed: 1)))
        LogoChoiceTile(model: model, choice: stranger, source: .search).pick()
        #expect(sent.all.count == 1)
        LogoChoiceTile(model: model, choice: choices[1], source: .search).pick()
        #expect(sent.all.last == .setProjectLogo(projectPath: F.path, candidatePath: "docs/logo.png"))
        #expect(model.logos.search == nil)
        // The grid is gone: a second click on the same tile does nothing.
        model.pickLogo(choices[1], from: .search)
        #expect(sent.all.count == 2)
    }

    @Test func aSearchCanBeClosedAndNeedsAPageAndALink() throws {
        let model = makeModel()
        model.findProjectLogos()
        LogoSearchResults(model: model, search: try #require(model.logos.search)).close()
        #expect(model.logos.search == nil)
        model.apply(.projectLogoCandidates(projectPath: F.path, items: LogoFixtures.candidates))
        #expect(model.logos.search == nil)

        let choice = try #require(LogoChoiceModel(LogoFixtures.candidates[0]))
        model.apply(.failed("no route"))
        #expect(!model.canChangeLogo)
        model.findProjectLogos()
        model.pickLogo(choice, from: .search)
        model.beginLogoFilePick()
        model.clearProjectLogo()
        model.logoFilePicked(.success(URL(fileURLWithPath: "/nowhere.png")))
        #expect(sent.all == [.findProjectLogos(projectPath: F.path)])
        #expect(!model.logos.isPickingFile)

        let bare = makeModel(page: false)
        bare.findProjectLogos()
        bare.pickLogo(choice, from: .search)
        #expect(!bare.canChangeLogo && bare.logos.search == nil)
    }

    // MARK: A file, or none

    @Test func aPickedFileIsCheckedHereAndSentAsASmallPNG() throws {
        let model = makeModel()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mc-logo-pick-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        ProjectLogoCard(model: model, page: model.projectPage!).chooseFile()
        #expect(model.logos.isPickingFile)

        let good = directory.appendingPathComponent("big.png")
        try LogoFixtures.png(size: 600).write(to: good)
        model.logoFilePicked(.success(good))
        guard case .setProjectLogo(F.path, nil, let image?)? = sent.all.last else {
            Issue.record("nothing sent")
            return
        }
        #expect(LogoRasterizer.decodeStored(image, maxPixels: 256, maxBytes: ProjectLogoLimits.maxPNGBytes)?.width == 256)

        // Refused here, with the reason: a script, a file over the limit, a folder, nothing.
        let script = directory.appendingPathComponent("logo.png")
        try Data("#!/bin/sh\nrm -rf /\n".utf8).write(to: script)
        model.logoFilePicked(.success(script))
        #expect(model.toast?.message == "That file can’t be the logo: not a PNG, JPEG, ICNS or SVG image.")
        let huge = directory.appendingPathComponent("huge.png")
        try (LogoFixtures.png() + Data(count: 1 << 20)).write(to: huge)
        model.logoFilePicked(.success(huge))
        #expect(model.toast?.message == "That file can’t be the logo: the image is too large (1 MB at most).")
        model.logoFilePicked(.success(directory))
        #expect(model.toast?.message == "That file can’t be the logo: the image cannot be read.")
        #expect(AppModel.readLogo(at: directory.appendingPathComponent("missing.png")) == .failure(.undecodable))
        model.logoFilePicked(.failure(CancellationError()))
        #expect(sent.all.count == 1)
    }

    @Test func removeClearsALogoThatIsThere() {
        let model = makeModel()
        let card = ProjectLogoCard(model: model, page: model.projectPage!)
        card.remove()
        #expect(sent.all.isEmpty)
        model.apply(listed(LogoFixtures.logo(F.path)))
        card.remove()
        #expect(sent.all.last == .setProjectLogo(projectPath: F.path))
        #expect(ProjectLogoCard.caption(hasLogo: true) != ProjectLogoCard.caption(hasLogo: false))
    }

    // MARK: Proposals in the thread

    @Test func aProposedLogoIsSetOnlyByTheUsersPick() throws {
        let model = makeModel()
        let page = try #require(model.projectPage)
        let message = LogoFixtures.proposal(1, .chooseProjectLogo(projectPath: F.path, candidates: LogoFixtures.candidates))
        model.apply(.threadMessage(message))
        #expect(sent.all.isEmpty)
        let proposal = try #require(page.logoProposal(message.id))
        #expect(proposal.choices.count == 4 && page.thread.last?.proposal == nil && page.thread.last?.replyProposal == nil)
        // A choice of some other message's sets nothing.
        let stranger = try #require(LogoChoiceModel(LogoFixtures.candidate("elsewhere.png", seed: 1)))
        model.pickLogo(stranger, from: .message(message.id))
        model.pickLogo(proposal.choices[0], from: .message(Fixtures.id(999)))
        #expect(sent.all.isEmpty)
        LogoChoiceTile(model: model, choice: proposal.choices[2], source: .message(message.id)).pick()
        #expect(sent.all == [.setProjectLogo(projectPath: F.path, candidatePath: "public/favicon.png")])
        #expect(page.started.contains(.message(message.id)))
        model.pickLogo(proposal.choices[0], from: .message(message.id))
        #expect(sent.all.count == 1)
    }

    @Test func proposalsForOtherProjectsOrWithoutImagesAreNotCards() throws {
        let model = makeModel()
        let page = try #require(model.projectPage)
        let junk = ProjectLogoCandidate(relativePath: "x.png", thumbnail: Data("x".utf8))
        model.apply(.threadMessage(LogoFixtures.proposal(1, .chooseProjectLogo(projectPath: F.other, candidates: LogoFixtures.candidates))))
        model.apply(.threadMessage(LogoFixtures.proposal(2, .chooseProjectLogo(projectPath: F.path, candidates: [junk]))))
        model.apply(.threadMessage(LogoFixtures.proposal(3, .replyToSession(sessionId: "s-21c9", text: "\u{202E}"))))
        // Only the supervisor's own messages carry a proposal.
        model.apply(.threadMessage(ThreadMessage(
            id: Fixtures.id(304), projectPath: F.path, role: .user, body: "hi", at: Fixtures.now, ideaId: nil,
            action: .replyToSession(sessionId: "s-21c9", text: "Do it"))))
        #expect(page.thread.suffix(4).allSatisfy { $0.logoProposal == nil && $0.replyProposal == nil && $0.proposal == nil })
        // Seven candidates: six shown.
        let many = (0..<7).map { LogoFixtures.candidate("logo-\($0).png", seed: $0) }
        model.apply(.threadMessage(LogoFixtures.proposal(5, .chooseProjectLogo(projectPath: F.path, candidates: many))))
        #expect(page.logoProposal(Fixtures.id(305))?.choices.count == ProjectLogoLimits.maxProposed)
    }

    @Test func aProposedReplyIsSentOnceOnConfirmation() throws {
        let model = makeModel()
        let page = try #require(model.projectPage)
        let session = try #require(model.projectPageSessions.first)
        let message = LogoFixtures.proposal(1, .replyToSession(sessionId: session.id, text: "Please run the tests.\u{202E}"))
        let foreign = LogoFixtures.proposal(2, .replyToSession(sessionId: "s-7f3a", text: "Not this project's session"))
        let gone = LogoFixtures.proposal(3, .replyToSession(sessionId: "ghost", text: "Nobody there"))
        [message, foreign, gone].forEach { model.apply(.threadMessage($0)) }
        let proposal = try #require(page.replyProposal(message.id))
        #expect(proposal.text == "Please run the tests.")
        #expect(ReplyProposalCard.sessionName(proposal, in: model) == session.name)
        #expect(ReplyProposalCard.canSend(proposal, in: model, gate: FullTextGate(proposal.text)))
        let ghost = try #require(page.replyProposal(gone.id))
        #expect(ReplyProposalCard.sessionName(ghost, in: model) == "session ended" && !ReplyProposalCard.canSend(ghost, in: model, gate: FullTextGate(ghost.text)))

        model.sendProposedReply(messageId: foreign.id)
        model.sendProposedReply(messageId: gone.id)
        model.sendProposedReply(messageId: Fixtures.id(999))
        #expect(sent.all.isEmpty)
        ReplyProposalCard(model: model, messageId: message.id, proposal: proposal).send()
        #expect(sent.all == [.sendText(sessionId: session.id, text: "Please run the tests.")])
        model.sendProposedReply(messageId: message.id)
        #expect(sent.all.count == 1)

        let offline = makeModel()
        offline.apply(.threadMessage(message))
        offline.apply(.failed("no route"))
        offline.sendProposedReply(messageId: message.id)
        #expect(!ReplyProposalCard.canSend(proposal, in: offline, gate: FullTextGate(proposal.text)))
        #expect(sent.all.count == 1)
    }

    // MARK: Where a project is named

    @Test func aSessionsProjectIsKnownForItsBadge() throws {
        let model = makeModel(page: false)
        #expect(model.projectPath(ofSession: "s-7f3a") == F.other)
        #expect(model.projectPath(ofSession: "ghost").isEmpty)
        // The panel's chip: the project, the session's project, the decision's project, or none.
        model.supervisorPanel.contextMode = .pinned(.project(F.path))
        #expect(model.panelContextProject?.path == F.path && model.panelContextProject?.name == "mission-control")
        model.supervisorPanel.contextMode = .pinned(.session("s-7f3a"))
        #expect(model.panelContextProject?.name == "atelier")
        model.supervisorPanel.contextMode = .pinned(.decision(Fixtures.id(1)))
        #expect(model.panelContextProject?.path == model.projectPath(ofSession: Fixtures.decisions[0].sessionId))
        model.supervisorPanel.contextMode = .pinned(.decision(Fixtures.id(999)))
        #expect(model.panelContextProject == nil)
        model.supervisorPanel.contextMode = .pinned(.session("ghost"))
        #expect(model.panelContextProject == nil)
        model.supervisorPanel.contextMode = .pinned(.dashboard)
        #expect(model.panelContextProject == nil)
        model.supervisorPanel.contextMode = .removed
        #expect(model.panelContextProject == nil)
    }

    @Test func theSidebarRowCountsLiveSessionsAndSaysWhoNeedsYou() throws {
        let model = makeModel(page: false)
        let atelier = try #require(model.sidebarProjects.first { $0.name == "atelier" })
        #expect(atelier.liveCount == atelier.sessions.count && atelier.isWaiting)
        #expect(ProjectRow.tooltip(for: atelier) == "atelier · 1 session · needs you")
        let idle = try #require(model.sidebarProjects.first { $0.name == "ingest-worker" })
        #expect(ProjectRow.tooltip(for: idle) == "ingest-worker · 0 sessions")
        let done = SidebarProject(
            id: "/p", name: "p", isWaiting: false,
            sessions: [.done, .errored, .working, .interrupted].enumerated().map { index, status in
                SessionRowModel(Fixtures.session("s-\(index)", project: "p", status: status, age: 1, task: nil))
            })
        #expect(done.liveCount == 2)
    }

    @Test func aMonogramsTintIsStableAndQuiet() {
        #expect(ProjectBadge.tintIndex(for: "/Users/me/code/atelier") == ProjectBadge.tintIndex(for: "/Users/me/code/atelier"))
        let indices = Set(Fixtures.projects.map { ProjectBadge.tintIndex(for: $0.path) })
        #expect(indices.count > 1 && indices.allSatisfy { Palette.monogramTints.indices.contains($0) })
        #expect(ProjectBadge.tintIndex(for: "") == 1)
        #expect(ProjectBadge.tint(for: "") == Palette.monogramTints[1])
        #expect(!Palette.monogramTints.contains(Palette.accent))
    }

    // MARK: Notifications

    @Test func aNotificationCarriesTheProjectsLogoWhenItIsHeld() async throws {
        let model = makeModel(page: false)
        let center = FakeNotificationCenter()
        let router = NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {})
        router.logoDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("mc-logo-note-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: router.logoDirectory) }
        let plain = UNNotificationRequest(identifier: "n", content: UNMutableNotificationContent(), trigger: nil)
        // No logo held, or no such session: unchanged.
        #expect(router.withLogo(plain, sessionId: "s-7f3a") === plain)
        #expect(router.withLogo(plain, sessionId: "ghost") === plain)

        LogoFixtures.give(model, logosTo: [F.other])
        let hash = try #require(model.logos.hashes[F.other])
        let decorated = router.withLogo(plain, sessionId: "s-7f3a")
        #expect(decorated.identifier == "n" && decorated.content.attachments.map(\.identifier) == [hash])
        let record = Fixtures.decision(40, session: "s-7f3a", headline: "Run the tests", detail: "swift test", age: 1)
        await router.handle(.event(seq: 50, .decisionCreated(record)))
        #expect(center.added.last?.content.attachments.count == 1)

        // Nowhere to write the copy: the notification goes without a logo.
        let blocked = router.logoDirectory.appendingPathComponent("file")
        try Data().write(to: blocked)
        router.logoDirectory = blocked
        #expect(router.withLogo(plain, sessionId: "s-7f3a") === plain)
    }

    @Test func theRunningHostsSupervisorToolsReadThroughTheEngine() async throws {
        let root = try HostRoot(ntfyEnabled: false)
        defer { root.cleanUp() }
        let runtime = makeRuntime(root)
        #expect(await runtime.supervisorReads(sessionId: "ghost").isEmpty)
        try await runtime.start()
        #expect(await runtime.supervisorReads(sessionId: "ghost").isEmpty)
        runtime.stop()
    }
}
