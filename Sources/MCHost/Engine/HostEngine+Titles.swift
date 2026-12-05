import Foundation
import MCProtocol

/// The names users give sessions (W4-NAME). Not sensitive: no presence proof. A session the
/// host does not know (gone, or never there) is answered with "unknown session", which a
/// client that saw it go does not show (W4-FIX).
extension HostEngine {
    func renameSession(_ sessionId: String, title raw: String?) -> [ServerMessage] {
        let title: String?
        switch SessionTitle.check(raw) {
        case .success(let checked): title = checked
        case .failure(let refusal): return [.error(refusal.message)]
        }
        do {
            guard let session = try session(sessionId) else { return [.error(HostErrorText.unknownSession)] }
            guard session.title != title else { return [] }
            try store.setTitle(title, sessionId: sessionId)
            log("host: session \(sessionId) " + (title == nil ? "unnamed" : "renamed"))
            try emit(.sessionUpdated(session.with(title: title)))
            return []
        } catch {
            log("host: renaming a session failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }
}
