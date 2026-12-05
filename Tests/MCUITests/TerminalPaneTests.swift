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
@Suite(.testWindows)
struct TerminalPaneTests {
    static let system = TerminalSystem.fake(variables: ["PATH": "/usr/bin"], executables: ["/opt/homebrew/bin/tmux"])

    @Test func remoteAttachUsesSshWithAnExactQuotedTarget() throws {
        let host = try #require(HostAddress("me@studio.local"))
        let command = try TerminalCommand.attach(sessionName: "atelier-7f3a", host: host, system: Self.system).get()
        #expect(command.executable == "/usr/bin/ssh")
        #expect(command.arguments == [
            "-t", "--", "me@studio.local",
            "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L mission-control attach -t '=atelier-7f3a'",
        ])
    }

    @Test func localAttachRunsTmuxDirectly() throws {
        let command = try TerminalCommand.attach(sessionName: "atelier-7f3a", host: nil, system: Self.system).get()
        #expect(command.executable == "/opt/homebrew/bin/tmux")
        #expect(command.arguments == ["-L", "mission-control", "attach", "-t", "=atelier-7f3a"])
    }

    nonisolated static let unsafeNames = [
        "", "Atelier", "a b", "a;rm -rf ~", "a'b", "$(id)", "a:1", "a.b", "a\nb", "über", "prod\u{200B}",
        String(repeating: "a", count: 65),
    ]

    @Test(arguments: unsafeNames)
    func unsafeNamesAreRefused(name: String) {
        #expect(TerminalCommand.attach(sessionName: name, host: HostAddress("studio"), system: Self.system) == .failure(.unsafeSessionName))
        #expect(TerminalCommand.attach(sessionName: name, host: nil, system: Self.system) == .failure(.unsafeSessionName))
    }

    @Test func longestValidName() {
        let name = String(repeating: "a", count: 64)
        #expect((try? TerminalCommand.attach(sessionName: name, host: nil, system: Self.system).get()) != nil)
    }

    @Test func hostViewStartsTheCommandThroughTheLauncherWithTheTheme() {
        let recorder = LaunchRecorder()
        let command = try! TerminalCommand.attach(sessionName: "docs-site-9b10", host: nil, system: Self.system).get()
        let theme = TerminalTheme.forScheme(.light)
        let host = TerminalHostView(command: command, launcher: recorder.launcher, theme: theme)
        let view = host.makeTerminal()
        #expect(recorder.commands == [command])
        #expect(view.nativeBackgroundColor == theme.background)
        #expect(view.nativeForegroundColor == theme.foreground)
        #expect(view.font == TerminalFont.standard.resolve())
        TerminalHostView.dismantleNSView(view, coordinator: ())
    }

    @Test func aChangedFontReachesAnOpenTerminal() {
        let recorder = LaunchRecorder()
        let command = try! TerminalCommand.attach(sessionName: "docs-site-9b10", host: nil, system: Self.system).get()
        let theme = TerminalTheme.forScheme(.dark)
        let view = TerminalHostView(command: command, launcher: recorder.launcher, theme: theme).makeTerminal()
        let menlo = TerminalFont(family: "Menlo", size: 15)
        TerminalHostView(command: command, launcher: recorder.launcher, theme: theme, font: menlo).applyFont(to: view)
        #expect(view.font == menlo.resolve())
        TerminalHostView(command: command, launcher: recorder.launcher, theme: theme, font: menlo).applyFont(to: view)
        #expect(view.font.familyName == "Menlo")
        TerminalHostView.dismantleNSView(view, coordinator: ())
    }

    @Test func theTerminalTakesTheKeyboardWhenShownAndWhenClicked() async throws {
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let other = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        let terminal = FocusingTerminalView(frame: CGRect(x: 0, y: 40, width: 300, height: 200))
        window.contentView?.addSubview(other)
        window.contentView?.addSubview(terminal)
        #expect(await eventually { window.firstResponder === terminal })

        // Something else takes the keyboard; a click on the terminal takes it back.
        window.makeFirstResponder(other)
        #expect(window.firstResponder !== terminal)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 50, y: 100), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        terminal.mouseDown(with: click)
        #expect(await eventually { window.firstResponder === terminal })

        // Already focused: nothing changes. Without a window: nothing happens.
        terminal.takeKeyboard()
        #expect(await eventually { window.firstResponder === terminal })
        terminal.removeFromSuperview()
        terminal.takeKeyboard()
        try await settle()
    }

    /// The wheel goes to tmux (it scrolls the pane's history), clicks and drags never: a drag
    /// selects text here.
    @Test func onlyTheWheelIsReportedToTmux() throws {
        let terminal = FocusingTerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        terminal.feed(text: "\u{1b}[?1002h\u{1b}[?1006h") // tmux asks for the mouse
        #expect(terminal.allowMouseReporting)
        var seen: [Bool] = []
        terminal.local { seen.append(terminal.allowMouseReporting) }
        #expect(seen == [false] && terminal.allowMouseReporting)
        #expect(terminal.pointerCursor(modifiers: []) == .iBeam)
        let types: [NSEvent.EventType] = [.leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                          .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        for type in types {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseUp: terminal.mouseUp(with: event)
            case .leftMouseDragged: terminal.mouseDragged(with: event)
            case .rightMouseDown: terminal.rightMouseDown(with: event)
            case .rightMouseUp: terminal.rightMouseUp(with: event)
            case .rightMouseDragged: terminal.rightMouseDragged(with: event)
            case .otherMouseDown: terminal.otherMouseDown(with: event)
            case .otherMouseUp: terminal.otherMouseUp(with: event)
            default: terminal.otherMouseDragged(with: event)
            }
            #expect(terminal.allowMouseReporting)
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test func themesDifferPerScheme() {
        #expect(TerminalTheme.forScheme(.dark) != TerminalTheme.forScheme(.light))
    }

    /// Black and grey neutrals, blue only as the accent (the caret).
    @Test(arguments: [ColorScheme.light, .dark])
    func themeIsNeutralGreyWithABlueCaret(_ scheme: ColorScheme) throws {
        let theme = TerminalTheme.forScheme(scheme)
        for color in [theme.background, theme.foreground] {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            #expect(channels.max()! - channels.min()! < 0.02)
        }
        let caret = try #require(theme.caret.usingColorSpace(.sRGB))
        #expect(caret.blueComponent > caret.redComponent + 0.3)
    }

    @Test func paneStartsTheTerminalWhenRendered() {
        let recorder = LaunchRecorder()
        let pane = TerminalPane(sessionName: "docs-site-9b10", host: HostAddress("studio"))
            .environment(\.terminalLauncher, recorder.launcher)
            .environment(\.terminalSystem, Self.system)
            .frame(width: 400, height: 200)
        let controller = NSHostingController(rootView: pane)
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        controller.view.layoutSubtreeIfNeeded()
        #expect(recorder.commands.first?.executable == "/usr/bin/ssh")
        #expect(recorder.commands.first?.environment.first?.hasPrefix("PATH=") == true)
    }

    @Test func paneShowsMissingTmux() {
        let recorder = LaunchRecorder()
        let pane = TerminalPane(sessionName: "docs-site-9b10", host: nil)
            .environment(\.terminalLauncher, recorder.launcher)
            .environment(\.terminalSystem, .fake(executables: []))
            .frame(width: 400, height: 200)
        let controller = NSHostingController(rootView: pane)
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        controller.view.layoutSubtreeIfNeeded()
        #expect(recorder.commands.isEmpty)
    }

    @Test func liveLauncherStartsAProcessWithTheEnvironment() {
        let view = LocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let command = TerminalCommand(executable: "/usr/bin/true", arguments: [], environment: ["PATH=/usr/bin"])
        TerminalLauncher.live.start(view, command)
        #expect(view.process.running)
        view.terminate()
    }
}
