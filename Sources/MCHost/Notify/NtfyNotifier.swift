import Foundation
import MCProtocol

/// Sends a headline-only phone push through ntfy. Never throws and never logs the
/// topic or full URL, only the server host and the HTTP status.
public struct NtfyNotifier: Sendable {
    private static let maxHeadlineLength = 120
    private static let title = "AI Mission Control"

    private let config: NtfyConfig
    private let http: any HTTPPosting
    private let log: @Sendable (String) -> Void

    public init(config: NtfyConfig, http: any HTTPPosting, log: @escaping @Sendable (String) -> Void) {
        self.config = config
        self.http = http
        self.log = log
    }

    public func notify(headline: String) async {
        guard config.enabled else { return }
        guard let host = config.validatedHost, config.hasSafeTopic else {
            log("ntfy: config invalid, nothing sent")
            return
        }
        let text = TextSanitizer.plain(headline, maxLength: Self.maxHeadlineLength)
        guard !text.isEmpty else {
            log("ntfy: empty headline, nothing sent")
            return
        }
        let url = config.server.appendingPathComponent(config.topic)
        do {
            let status = try await http.post(url, body: Data(text.utf8), headers: ["Title": Self.title])
            if !(200..<300).contains(status) {
                log("ntfy: \(host) answered HTTP \(status)")
            }
        } catch {
            log("ntfy: request to \(host) failed")
        }
    }
}
