import CoreGraphics
import Foundation
import MCHost
import UserNotifications

/// A notification about a session carries its project's logo, when this client holds it.
extension NotificationRouter {
    /// `request` with the logo of the session's project attached; unchanged without one.
    func withLogo(_ request: UNNotificationRequest, sessionId: String) -> UNNotificationRequest {
        guard let hash = model.logos.hashes[model.projectPath(ofSession: sessionId)],
              let image = model.logos.images[hash], let attachment = Self.attachment(image, name: hash, in: logoDirectory),
              let content = request.content.mutableCopy() as? UNMutableNotificationContent
        else { return request }
        content.attachments = [attachment]
        return UNNotificationRequest(identifier: request.identifier, content: content, trigger: request.trigger)
    }

    /// The image as an attachment. The system moves an attachment's file into its own store,
    /// so each notification gets its own copy; nil when it cannot be written.
    static func attachment(_ image: CGImage, name: String, in directory: URL) -> UNNotificationAttachment? {
        let url = directory.appendingPathComponent(name + "-" + UUID().uuidString + ".png")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try LogoRasterizer.png(of: image).write(to: url)
            return try UNNotificationAttachment(identifier: name, url: url)
        } catch {
            return nil
        }
    }
}
