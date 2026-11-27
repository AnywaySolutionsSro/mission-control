import ServiceManagement

/// The parts of `SMAppService` used to open the app at login, so tests can record them.
@MainActor
public protocol LoginItemService: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Opens the app at login on the host, so the Studio's sockets come back after a restart.
@MainActor
public struct LoginItem {
    private let service: any LoginItemService
    private let log: @MainActor (String) -> Void

    public init(service: any LoginItemService, log: @escaping @MainActor (String) -> Void = AppLog.notice) {
        self.service = service
        self.log = log
    }

    /// Registers only when not registered yet: an item the user turned off, or one waiting
    /// for approval in System Settings, is left alone.
    public func enable() {
        guard service.status == .notRegistered else { return }
        do {
            try service.register()
        } catch {
            log("login item: registering failed")
        }
    }

    /// Removes the item (a laptop never opens the host at login). One that is not
    /// registered is left alone.
    public func disable() {
        guard service.status == .enabled || service.status == .requiresApproval else { return }
        do {
            try service.unregister()
        } catch {
            log("login item: unregistering failed")
        }
    }
}
