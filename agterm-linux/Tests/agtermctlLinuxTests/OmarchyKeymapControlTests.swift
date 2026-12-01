import Foundation
import LinuxIntegrations
import Testing
import agtermCore
@testable import agtermctlKit
@testable import agtermctlLinux

@Suite("Omarchy keymap control requests")
struct OmarchyKeymapControlTests {
    private let socket = "/tmp/agterm test.sock"
    private let window = "firing-window"
    private let session = "firing-session"

    @Test func omarchyProfileCommandsParseOffline() throws {
        let profile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/linux/keymaps/omarchy.conf")
        let loaded = parseLinuxKeymap(try String(contentsOf: profile, encoding: .utf8))
        #expect(loaded.diagnostics.isEmpty)

        var expected = expectedRequests()
        var matcher = CustomCommandEngine(commands: loaded.keymap.commands,
                                          builtinSequences: loaded.keymap.builtinSequences)
        for command in loaded.keymap.commands {
            let parsed = try AgtermctlLinux.parseAsRoot(expandedArguments(command.command))
            let requestCommand = try #require(parsed as? any RequestCommand)
            #expect(requestCommand.options.socketPath(env: ["AGTERM_CONTROL_SOCKET": "/tmp/wrong.sock"]) == socket)
            let request = try requestCommand.makeRequest()
            for shortcut in command.shortcut.split(separator: "|").map(String.init) {
                let chords = try #require(parseKeybind(shortcut))
                for chord in chords.dropLast() { #expect(matcher.advance(chord) == .armed) }
                let last = try #require(chords.last)
                #expect(matcher.advance(last) == .fired(command))
                #expect(request == expected.removeValue(forKey: shortcut),
                        "Unexpected request for \(shortcut) (\(command.name))")
            }
        }
        #expect(expected.isEmpty, "Missing requests for \(expected.keys.sorted())")
    }

    // Expand the profile's quoted context tokens as single arguments. Reject words outside the
    // profile's shell grammar so the test never runs the command or connects to a socket.
    private func expandedArguments(_ command: String) throws -> [String] {
        let tokens = [
            #""${AGT_SOCKET:?}""#: socket,
            #""${AGT_WINDOW_ID:?}""#: window,
            #""${AGT_SESSION_ID:?}""#: session,
        ]
        let words = command.split(separator: " ").map(String.init)
        try #require(words.first == "agtermctl")
        return try words.dropFirst().map { word in
            if let value = tokens[word] { return value }
            try #require(word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-.".contains($0)) })
            return word
        }
    }

    private func expectedRequests() -> [String: ControlRequest] {
        var requests: [String: ControlRequest] = [
            "ctrl+space>h": targeted(.sessionSplit, ControlArgs(mode: "on", axis: "horizontal")),
            "ctrl+space>v": targeted(.sessionSplit, ControlArgs(mode: "on", axis: "vertical")),
            "ctrl+space>up": targeted(.sessionFocus, ControlArgs(pane: "top")),
            "ctrl+space>down": targeted(.sessionFocus, ControlArgs(pane: "bottom")),
            "ctrl+space>;": targeted(.sessionFocus, ControlArgs(pane: "other")),
            "ctrl+alt+shift+left": targeted(.sessionResize, ControlArgs(pane: "right", ratioDelta: 0.05)),
            "ctrl+alt+shift+right": targeted(.sessionResize, ControlArgs(pane: "left", ratioDelta: 0.05)),
            "ctrl+alt+shift+up": targeted(.sessionResize, ControlArgs(pane: "bottom", ratioDelta: 0.05)),
            "ctrl+alt+shift+down": targeted(.sessionResize, ControlArgs(pane: "top", ratioDelta: 0.05)),
            "alt+shift+left": targeted(.sessionMove, ControlArgs(to: "up")),
            "alt+shift+right": targeted(.sessionMove, ControlArgs(to: "down")),
            "ctrl+space>q": ControlRequest(cmd: .keymapReload),
        ]
        for number in 1...9 {
            var args = ControlArgs(to: String(number))
            args.window = window
            let request = ControlRequest(cmd: .sessionGo, args: args)
            requests["alt+\(number)"] = request
            requests["ctrl+space>\(number)"] = request
        }
        return requests
    }

    private func targeted(_ command: Command, _ arguments: ControlArgs) -> ControlRequest {
        var args = arguments
        args.window = window
        return ControlRequest(cmd: command, target: session, args: args)
    }
}
