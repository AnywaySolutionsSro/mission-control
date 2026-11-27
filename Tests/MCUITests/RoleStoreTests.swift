import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A private defaults domain, removed when the test ends.
final class ScratchDefaults {
    let name = "mc-tests-" + UUID().uuidString
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}

struct RoleStoreTests {
    let scratch = ScratchDefaults()

    @Test func roleRawValuesAndHostingRoles() {
        #expect(AppRole.allCases.map(\.rawValue) == ["host", "client", "both"])
        #expect(AppRole.host.runsHost)
        #expect(AppRole.both.runsHost)
        #expect(!AppRole.client.runsHost)
    }

    @Test func firstLaunchHasNoRole() {
        let store = RoleStore(defaults: scratch.defaults)
        #expect(store.role == nil)
        #expect(store.clientConfig == nil)
    }

    @Test func roleAndClientConfigPersistAcrossStores() throws {
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/mc/control.sock"))
        RoleStore(defaults: scratch.defaults).save(role: .client, clientConfig: config)
        let reopened = RoleStore(defaults: scratch.defaults)
        #expect(reopened.role == .client)
        #expect(reopened.clientConfig == config)
    }

    @Test func savingWithoutAClientConfigClearsTheOldOne() throws {
        let store = RoleStore(defaults: scratch.defaults)
        store.save(role: .client, clientConfig: ClientConfig(host: "studio", socketPath: "/tmp/c.sock"))
        store.save(role: .both, clientConfig: nil)
        #expect(store.role == .both)
        #expect(store.clientConfig == nil)
    }

    @Test func resetForgetsTheRole() {
        let store = RoleStore(defaults: scratch.defaults)
        store.save(role: .both, clientConfig: nil)
        store.reset()
        #expect(store.role == nil)
    }

    @Test func corruptValuesReadAsUnset() {
        scratch.defaults.set("admin", forKey: RoleStore.roleKey)
        scratch.defaults.set(Data("{\"host\":\"-oProxyCommand=x\",\"socketPath\":\"/a\"}".utf8), forKey: RoleStore.clientKey)
        let store = RoleStore(defaults: scratch.defaults)
        #expect(store.role == nil)
        #expect(store.clientConfig == nil)
    }

    @Test func storedConfigIsRevalidatedOnLoad() {
        scratch.defaults.set(Data(#"{"host":"studio","socketPath":"relative.sock"}"#.utf8), forKey: RoleStore.clientKey)
        #expect(RoleStore(defaults: scratch.defaults).clientConfig == nil)
    }
}

struct ClientConfigTests {
    @Test func acceptsASafeAbsoluteSocketPath() throws {
        let config = try #require(ClientConfig(
            host: " me@studio.local ",
            socketPath: "/Users/me/Library/Application Support/MissionControl/control.sock"
        ))
        #expect(config.host == HostAddress("me@studio.local"))
        #expect(config.socketPath == "/Users/me/Library/Application Support/MissionControl/control.sock")
    }

    @Test(arguments: ["", "relative/control.sock", "/tmp/$(reboot)", "/tmp/a'b", "/tmp/a\nb", "~/control.sock"])
    func rejectsUnsafeSocketPaths(_ path: String) {
        #expect(ClientConfig(host: "studio", socketPath: path) == nil)
        #expect(!ClientConfig.isValidSocketPath(path))
    }

    @Test(arguments: ["", "-oProxyCommand=x", "a@b@c", "studio local"])
    func rejectsUnsafeHosts(_ host: String) {
        #expect(ClientConfig(host: host, socketPath: "/tmp/c.sock") == nil)
    }

    @Test func defaultSocketPathComesFromTheRemoteUser() {
        #expect(ClientConfig.defaultSocketPath(forHost: "jakub@studio.local")
            == "/Users/jakub/Library/Application Support/MissionControl/control.sock")
        #expect(ClientConfig.defaultSocketPath(forHost: " jakub@studio ")
            == "/Users/jakub/Library/Application Support/MissionControl/control.sock")
        #expect(ClientConfig.defaultSocketPath(forHost: "studio.local") == nil)
        #expect(ClientConfig.defaultSocketPath(forHost: "bad user@studio") == nil)
    }

    @Test func decodingValidates() throws {
        let good = Data(#"{"host":"studio","socketPath":"/tmp/c.sock"}"#.utf8)
        #expect(try JSONDecoder().decode(ClientConfig.self, from: good).socketPath == "/tmp/c.sock")
        let bad = Data(#"{"host":"studio","socketPath":"/tmp/`x`"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ClientConfig.self, from: bad) }
    }
}

struct LaunchOptionsTests {
    @Test func defaultsToTheWindowedAppAndTheStandardRoot() throws {
        let options = try LaunchOptions.parse(arguments: ["/Applications/MC.app/Contents/MacOS/MissionControl"], environment: [:])
        #expect(options == LaunchOptions(hostOnly: false, hostRoot: nil))
        #expect(options.paths == .standard())
    }

    @Test func hostOnlyAndHostRoot() throws {
        let options = try LaunchOptions.parse(
            arguments: ["mc", "-NSDocumentRevisionsDebugMode", "YES", "--host-only"],
            environment: ["MC_HOST_ROOT": "/tmp/mc-test/../mc-root"]
        )
        #expect(options.hostOnly)
        #expect(options.hostRoot?.path == "/tmp/mc-root")
        #expect(options.paths.controlSocket.path == "/tmp/mc-root/control.sock")
    }

    @Test func theProgramNameIsNotAnOption() throws {
        #expect(try !LaunchOptions.parse(arguments: ["--host-only"], environment: [:]).hostOnly)
    }

    @Test(arguments: ["", "relative/root", "/tmp/a\u{0}b"])
    func rejectsAnUnusableHostRoot(_ root: String) {
        #expect(throws: LaunchOptionsError.invalidHostRoot) {
            try LaunchOptions.parse(arguments: ["mc", "--host-only"], environment: ["MC_HOST_ROOT": root])
        }
    }

    @Test func hostOnlyHonoursATmuxServerName() throws {
        let options = try LaunchOptions.parse(
            arguments: ["mc", "--host-only"], environment: ["MC_TMUX_SERVER": "mc-e2e_42"]
        )
        #expect(options.tmuxServer == "mc-e2e_42")
        #expect(options == LaunchOptions(hostOnly: true, hostRoot: nil, tmuxServer: "mc-e2e_42"))
    }

    @Test func theWindowedAppIgnoresTheTmuxServerName() throws {
        let options = try LaunchOptions.parse(arguments: ["mc"], environment: ["MC_TMUX_SERVER": "bad name!"])
        #expect(options.tmuxServer == nil)
        #expect(options.ignoredVariables == ["MC_TMUX_SERVER"])
        #expect(try LaunchOptions.parse(arguments: ["mc", "--host-only"], environment: [:]).tmuxServer == nil)
    }

    @Test(arguments: ["", "-leading-dash", "has space", "dot.name", "colon:name", String(repeating: "a", count: 65)])
    func rejectsAnUnsafeTmuxServerName(_ name: String) {
        #expect(throws: LaunchOptionsError.invalidTmuxServer) {
            try LaunchOptions.parse(arguments: ["mc", "--host-only"], environment: ["MC_TMUX_SERVER": name])
        }
    }

    /// Every combination of the two test-only variables (unset, valid, invalid) in both modes.
    @Test(arguments: [nil, "/tmp/mc-root", "relative"] as [String?], [nil, "mc-e2e", "bad name!"] as [String?])
    func theTestOnlyVariableMatrix(root: String?, server: String?) throws {
        var environment: [String: String] = [:]
        environment["MC_HOST_ROOT"] = root
        environment["MC_TMUX_SERVER"] = server

        // The windowed app never validates nor honours them; it reports which were set.
        let windowed = try LaunchOptions.parse(arguments: ["mc"], environment: environment)
        let expected = [root.map { _ in "MC_HOST_ROOT" }, server.map { _ in "MC_TMUX_SERVER" }].compactMap { $0 }
        #expect(windowed == LaunchOptions(hostOnly: false, hostRoot: nil, tmuxServer: nil, ignoredVariables: expected))
        #expect(windowed.paths == .standard())

        let arguments = ["mc", "--host-only"]
        if root == "relative" {
            #expect(throws: LaunchOptionsError.invalidHostRoot) {
                try LaunchOptions.parse(arguments: arguments, environment: environment)
            }
        } else if server == "bad name!" {
            #expect(throws: LaunchOptionsError.invalidTmuxServer) {
                try LaunchOptions.parse(arguments: arguments, environment: environment)
            }
        } else {
            let options = try LaunchOptions.parse(arguments: arguments, environment: environment)
            #expect(options == LaunchOptions(
                hostOnly: true, hostRoot: root.map { URL(fileURLWithPath: $0) }, tmuxServer: server, ignoredVariables: []
            ))
        }
    }

    @Test func theWindowedAppListsBothIgnoredVariablesInOrder() throws {
        let options = try LaunchOptions.parse(
            arguments: ["mc"], environment: ["MC_TMUX_SERVER": "-x", "MC_HOST_ROOT": "\u{0}"]
        )
        #expect(options.ignoredVariables == ["MC_HOST_ROOT", "MC_TMUX_SERVER"])
        #expect(options.hostRoot == nil && options.tmuxServer == nil)
    }

    @Test func errorsExplainThemselves() {
        #expect(LaunchOptionsError.invalidHostRoot.message == "MC_HOST_ROOT must be an absolute path")
        #expect(LaunchOptionsError.invalidTmuxServer.message
            == "MC_TMUX_SERVER must be 1 to 64 of A-Z, a-z, 0-9, _ and -, not starting with -")
    }

    @Test func currentReadsThisProcess() throws {
        let options = try LaunchOptions.current()
        #expect(!options.hostOnly)
    }
}
