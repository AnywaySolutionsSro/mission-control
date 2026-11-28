import Foundation
import MCClient

/// What a client (a laptop reaching the Studio over ssh) adds to the plain connection: one
/// shared ssh master, reconnect triggers and the offline cache. Nil for the local endpoint.
@MainActor
struct RemoteParts {
    let options: SSHOptions
    let master: SSHMaster
    let triggers: AsyncStream<ReconnectTrigger>?
    let cache: OfflineCacheKeeper?

    init?(endpoint: Endpoint, environment: AppEnvironment) {
        guard case .ssh(let config) = endpoint else { return nil }
        options = SSHOptions(controlDirectory: environment.sshControlDirectory())
        master = SSHMaster(host: config.host, options: options, launcher: environment.launcher)
        triggers = environment.reconnectTriggers()
        cache = environment.offlineCache.map { cache in
            OfflineCacheKeeper(store: OfflineCacheStore(cache: cache), host: config.host.value)
        }
    }
}
