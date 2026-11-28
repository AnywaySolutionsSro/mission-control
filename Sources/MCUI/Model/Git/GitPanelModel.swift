import AppKit
import Foundation
import MCProtocol
import Observation

/// A project's Git panel shown as a sheet.
public struct GitSheet: Identifiable, Equatable, Sendable {
    public let target: GitTarget
    public var id: GitTarget { target }
}

/// The Git panels' state: what the host last said about each checkout, the writing action
/// waiting for the user's confirmation, and the worktree choice for new sessions.
///
/// Nothing here writes on its own: Push, Create draft PR and Remove worktree only ask the
/// host for a preview; only `confirm()` (the confirmation sheet's Run) sends its token.
@MainActor
@Observable
public final class GitPanelModel {
    public static let refreshInterval: Duration = .seconds(60)

    public internal(set) var info: [GitTarget: GitInfo] = [:]
    /// The previewed action the confirmation sheet shows.
    public var preview: GitActionPreview?
    /// The project panel shown as a sheet.
    public var sheet: GitSheet?
    public internal(set) var lastResult: GitActionResult?
    /// New sessions start with this (Settings › Projects); off until the user turns it on.
    public private(set) var defaultIsolation: SessionIsolation = .sameCheckout
    /// The New session panel's choice for the session being started.
    public var newSessionIsolation: SessionIsolation = .sameCheckout

    @ObservationIgnored var send: (ClientMessage) -> Void = { _ in }
    @ObservationIgnored var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @ObservationIgnored private var defaults: SessionDefaults?

    public init() {}

    func useDefaults(_ defaults: SessionDefaults) {
        self.defaults = defaults
        defaultIsolation = defaults.isolation
        newSessionIsolation = defaultIsolation
    }

    public func setDefaultIsolation(_ isolation: SessionIsolation) {
        defaultIsolation = isolation
        defaults?.save(isolation: isolation)
    }

    /// The New session panel's switch.
    public var separateWorktree: Bool {
        get { newSessionIsolation == .worktree }
        set { newSessionIsolation = newValue ? .worktree : .sameCheckout }
    }

    /// Settings' switch.
    public var worktreeByDefault: Bool {
        get { defaultIsolation == .worktree }
        set { setDefaultIsolation(newValue ? .worktree : .sameCheckout) }
    }

    // MARK: Requests

    public func refresh(_ target: GitTarget) {
        send(.gitStatus(target: target))
    }

    /// Refreshes now and every `interval` until the task is cancelled (the panel went away).
    public func keepRefreshed(_ target: GitTarget, every interval: Duration = GitPanelModel.refreshInterval) async {
        repeat {
            refresh(target)
        } while (try? await Task.sleep(for: interval)) != nil
    }

    /// Asks the host what `action` would run. Nothing runs until `confirm()`.
    public func requestPreview(_ action: GitAction, for target: GitTarget) {
        send(.previewGitAction(target: target, action: action))
    }

    public func confirm() {
        guard let preview else { return }
        self.preview = nil
        send(.confirmGitAction(token: preview.token))
    }

    public func cancelPreview() {
        preview = nil
    }

    public func showProject(_ path: String) {
        sheet = GitSheet(target: .project(path: path))
    }

    public func closeSheet() {
        sheet = nil
    }

    /// Opens `address` in the browser only when it is an `https://github.com/…` link.
    @discardableResult
    public func open(_ address: String?) -> Bool {
        guard let checked = GitHubURL.checked(address), let url = URL(string: checked) else { return false }
        openURL(url)
        return true
    }

    // MARK: Replies

    func apply(_ message: ServerMessage) {
        switch message {
        case .gitInfo(let newInfo):
            info[newInfo.target] = newInfo
        case .gitActionPreview(let newPreview):
            preview = newPreview
        case .gitActionResult(let result):
            lastResult = result
        default:
            return
        }
    }
}
