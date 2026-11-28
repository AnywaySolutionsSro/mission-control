import Foundation
import MCProtocol

/// Who connects from outside (G5): every connection `mc-relay` announces is recorded, and
/// a device never seen before is announced to the Studio, to every connected client and
/// to the phone.
extension HostEngine {
    /// Records one connection. The address and fingerprint are reduced to their strict
    /// forms first (`ClientDevice.address(from:)`, `.fingerprint(from:)`), so nothing a
    /// relay sends reaches the log, a notification or the store as free text.
    public func noteClient(address rawAddress: String, keyFingerprint rawFingerprint: String?) {
        let address = ClientDevice.address(from: rawAddress)
        let fingerprint = ClientDevice.fingerprint(from: rawFingerprint)
        do {
            let now = clock()
            if try !store.isKnownClient(address: address, keyFingerprint: fingerprint),
               case .refuse(let warn) = newDevices.admit(at: now) {
                refuseNewDevice(warn: warn)
                return
            }
            let (device, isNew) = try store.recordClient(address: address, keyFingerprint: fingerprint, at: now)
            log("host: client connected from \(address) with key \(fingerprint ?? "unknown")\(isNew ? " (new device)" : "")")
            guard isNew else { return }
            notifyAlways(headline: Self.newClientHeadline)
            try emit(.clientConnected(device))
        } catch {
            log("host: could not record the client from \(address): \(error)")
        }
    }

    /// Past `NewDeviceLimiter`'s limit: nothing is recorded or announced per device; the
    /// first refusal in a window tells the user that devices keep trying.
    private func refuseNewDevice(warn: Bool) {
        log("host: a new device was not recorded: too many new devices in the last hour")
        if warn { notifyAlways(headline: Self.manyNewClientsHeadline) }
    }

    /// A process that is not `mc-relay` sent a relay hello on the control socket: nothing
    /// it claimed is recorded, shown or pushed. Logged without its text.
    func refusedRelayHello() {
        log("host: refused a relay hello from a process that is not mc-relay")
    }

    /// The devices that have connected through the relay, the latest first.
    public func clients() -> [ClientDevice] {
        do {
            return try store.clients()
        } catch {
            log("host: could not list clients: \(error)")
            return []
        }
    }

    /// The phone push. It names no address: ntfy is a third party, and the Studio's
    /// Settings › Security has the details.
    public static let newClientHeadline = "A new device connected to AI Mission Control"
    /// The push when new devices keep connecting (`NewDeviceLimiter`).
    public static let manyNewClientsHeadline = "Many new devices tried to connect to AI Mission Control"
}
