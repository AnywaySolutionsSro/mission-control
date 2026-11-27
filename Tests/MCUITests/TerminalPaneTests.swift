import AppKit
import MCProtocol
import SwiftTerm
import SwiftUI
import Testing
@testable import MCUI

@MainActor
final class LaunchRecorder {
    private(set) var commands: [TerminalCommand] = []

    var launcher: TerminalLauncher {
        TerminalLauncher { [self] _, command in commands.append(command) }
    }
}

@MainActor
struct TerminalPaneTests {
    @Test func remoteAttachUsesSshWithAnExactQuotedTarget() throws {
        let host = try #require(HostAddress("me@studio.local"))
        let command = TerminalCommand.attach(sessionName: "atelier-7f3a", host: host)
        #expect(command == TerminalCommand(
            executable: "/usr/bin/ssh",
            arguments: ["-t", "--", "me@studio.local", "tmux -L mission-control attach -t '=atelier-7f3a'"]
        ))
    }

    @Test func localAttachRunsTmuxDirectly() {
        let command = TerminalCommand.attach(sessionName: "atelier-7f3a", host: nil)
        #expect(command == TerminalCommand(
            executable: "/usr/bin/env",
            arguments: ["tmux", "-L", "mission-control", "attach", "-t", "=atelier-7f3a"]
        ))
    }

    nonisolated static let unsafeNames = [
        "", "Atelier", "a b", "a;rm -rf ~", "a'b", "$(id)", "a:1", "a.b", "a\nb", "über",
        String(repeating: "a", count: 65),
    ]

    @Test(arguments: unsafeNames)
    func unsafeNamesAreRefused(name: String) {
        #expect(TerminalCommand.attach(sessionName: name, host: HostAddress("studio")) == nil)
        #expect(TerminalCommand.attach(sessionName: name, host: nil) == nil)
    }

    @Test func longestValidName() {
        #expect(TerminalCommand.attach(sessionName: String(repeating: "a", count: 64), host: nil) != nil)
    }

    @Test func hostViewStartsTheCommandThroughTheLauncher() {
        let recorder = LaunchRecorder()
        let command = TerminalCommand.attach(sessionName: "docs-site-9b10", host: nil)!
        let host = TerminalHostView(command: command, launcher: recorder.launcher)
        let view = host.makeTerminal()
        #expect(recorder.commands == [command])
        TerminalHostView.dismantleNSView(view, coordinator: ())
    }

    @Test func paneStartsTheTerminalWhenRendered() {
        let recorder = LaunchRecorder()
        let pane = TerminalPane(sessionName: "docs-site-9b10", host: HostAddress("studio"))
            .environment(\.terminalLauncher, recorder.launcher)
            .frame(width: 400, height: 200)
        let controller = NSHostingController(rootView: pane)
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        controller.view.layoutSubtreeIfNeeded()
        #expect(recorder.commands.first?.executable == "/usr/bin/ssh")
    }

    @Test func liveLauncherStartsAProcess() {
        let view = LocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        TerminalLauncher.live.start(view, TerminalCommand(executable: "/usr/bin/true", arguments: []))
        #expect(view.process.running)
        view.terminate()
    }
}
