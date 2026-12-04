import ArgumentParser
import CoreFoundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import LinuxIntegrations
import Testing
import agtermCore
@testable import agtermctlLinux

@Suite("agtermctl integration command")
struct IntegrationCommandTests {
    @Test func omarchyKeymapInstallAndUninstallPreserveUserContent() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let config = fixture.root.appendingPathComponent("custom config", isDirectory: true)
        let keymap = config.appendingPathComponent("keymap.conf")
        let original = "# user keymap\r\nmap ctrl+shift+e new_session"
        try fixture.write(original, to: keymap)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keymap.path)
        let args = ["keymap", "--profile", "omarchy", "--config-dir", config.path]
        let install = ["integration", "install"] + args
        let uninstall = ["integration", "uninstall"] + args
        let preview = try fixture.run(install + ["--dry-run"])
        try #require(preview.status == 0, "\(preview.error)")
        #expect(try String(contentsOf: keymap, encoding: .utf8) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: config.path) == ["keymap.conf"])

        let installed = try fixture.run(install)
        try #require(installed.status == 0, "\(installed.error)")
        let merged = try String(contentsOf: keymap, encoding: .utf8)
        #expect(merged.contains("ctrl+space>h"))
        #expect(merged.hasSuffix(original))
        let files = try FileManager.default.contentsOfDirectory(atPath: config.path)
        let backup = try #require(files.first(where: { $0.hasPrefix("keymap.conf.omarchy-") }))
        #expect(try String(contentsOf: config.appendingPathComponent(backup), encoding: .utf8) == original)
        #expect(try FileManager.default.attributesOfItem(atPath: keymap.path)[.posixPermissions] as? Int == 0o600)
        #expect(try fixture.run(install).status == 0)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: config.path)) == Set(files))
        let added = "\n# edited while installed\n"
        try fixture.write(merged + added, to: keymap)
        #expect(try fixture.run(uninstall).status == 0)
        #expect(try String(contentsOf: keymap, encoding: .utf8) == original + added)
        let afterRemoval = try FileManager.default.contentsOfDirectory(atPath: config.path)
        #expect(try fixture.run(uninstall).status == 0)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: config.path)) == Set(afterRemoval))
        #expect(try String(contentsOf: config.appendingPathComponent(backup), encoding: .utf8) == original)
    }

    @Test func omarchyKeymapFreshInstallIsReversibleAndGuardsEdits() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let keymap = fixture.root.appendingPathComponent("state/config/keymap.conf")
        let install = ["integration", "install", "keymap", "--profile", "omarchy"]
        let uninstall = ["integration", "uninstall", "keymap", "--profile", "omarchy"]
        let installed = try fixture.run(install)
        try #require(installed.status == 0, "\(installed.error)")
        let merged = try String(contentsOf: keymap, encoding: .utf8)
        let edited = merged.replacingOccurrences(of: "ctrl+space>h", with: "ctrl+space>g")
        try fixture.write(edited, to: keymap)
        #expect(try fixture.run(uninstall).status != 0)
        #expect(try String(contentsOf: keymap, encoding: .utf8) == edited)
        try fixture.write(merged, to: keymap)
        #expect(try fixture.run(uninstall).status == 0)
        #expect(!FileManager.default.fileExists(atPath: keymap.path))
        let config = keymap.deletingLastPathComponent()
        let backup = try #require(FileManager.default.contentsOfDirectory(atPath: config.path)
            .first(where: { $0.hasPrefix("keymap.conf.omarchy-") }))
        #expect(try String(contentsOf: config.appendingPathComponent(backup), encoding: .utf8) == merged)
        #expect(try fixture.run(uninstall).status == 0)
    }

    @Test func omarchyKeymapInstallRefusesAUserShortcutCollision() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let keymap = fixture.root.appendingPathComponent("state/config/keymap.conf")
        let original = "command \"my split\" ctrl+space>h echo retained\n"
        try fixture.write(original, to: keymap)
        let result = try fixture.run(["integration", "install", "keymap", "--profile", "omarchy"])
        #expect(result.status != 0)
        #expect(result.error.contains("conflict"))
        #expect(try String(contentsOf: keymap, encoding: .utf8) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: keymap.deletingLastPathComponent().path) == ["keymap.conf"])
    }

    @Test func omarchyKeymapRefusesAnEditedOwnershipFlag() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let keymap = fixture.root.appendingPathComponent("state/config/keymap.conf")
        let profile = ["keymap", "--profile", "omarchy"]
        try fixture.write("", to: keymap)
        let installed = try fixture.run(["integration", "install"] + profile)
        try #require(installed.status == 0, "\(installed.error)")
        let merged = try String(contentsOf: keymap, encoding: .utf8)
        let edited = merged.replacingOccurrences(of: "omarchy existing ", with: "omarchy new ")
        try #require(edited != merged)
        try fixture.write(edited, to: keymap)

        #expect(try fixture.run(["integration", "uninstall"] + profile).status == 2)
        #expect(try String(contentsOf: keymap, encoding: .utf8) == edited)
    }

    @Test func omarchyKeymapPreservesADotfilesSymlinkAndBacksUpItsTarget() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let config = fixture.root.appendingPathComponent("state/config")
        let keymap = config.appendingPathComponent("keymap.conf")
        let target = fixture.root.appendingPathComponent("dotfiles/agterm.conf")
        let original = "# dotfiles keymap\n"
        try fixture.write(original, to: target)
        let fm = FileManager.default
        try fm.createDirectory(at: config, withIntermediateDirectories: true)
        let link = "../../dotfiles/agterm.conf"
        try fm.createSymbolicLink(atPath: keymap.path, withDestinationPath: link)
        let profile = ["keymap", "--profile", "omarchy"]

        let installed = try fixture.run(["integration", "install"] + profile)
        try #require(installed.status == 0, "\(installed.error)")
        let merged = try String(contentsOf: target, encoding: .utf8)
        #expect(merged.hasSuffix(original))
        #expect(try fm.destinationOfSymbolicLink(atPath: keymap.path) == link)
        let dotfiles = target.deletingLastPathComponent()
        let backups = try fm.contentsOfDirectory(atPath: dotfiles.path).filter { $0.hasPrefix("agterm.conf.omarchy-") }
        let backup = try #require(backups.first)
        #expect(try String(contentsOf: dotfiles.appendingPathComponent(backup), encoding: .utf8) == original)

        #expect(try fixture.run(["integration", "uninstall"] + profile).status == 0)
        #expect(try String(contentsOf: target, encoding: .utf8) == original)
        #expect(try fm.destinationOfSymbolicLink(atPath: keymap.path) == link)
    }

    @Test(arguments: ["command \"Mine\" ctrl+shift+t|alt+x echo hi\n", "map ctrl+shift+t toggle_flag\n"])
    func omarchyKeymapAcceptsAnExistingLinuxDefaultConflict(original: String) throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let keymap = fixture.root.appendingPathComponent("state/config/keymap.conf")
        try fixture.write(original, to: keymap)
        let arguments = ["integration", "install", "keymap", "--profile", "omarchy"]
        let preview = try fixture.run(arguments + ["--dry-run"])
        try #require(preview.status == 0, "\(preview.output) \(preview.error)")
        try #require(fixture.run(arguments).status == 0)
        let merged = try String(contentsOf: keymap, encoding: .utf8)
        try #require(merged.hasSuffix(original))
        let baseline = parseLinuxKeymap(original)
        let installed = parseLinuxKeymap(merged)
        #expect(baseline.diagnostics.count == 1)
        let profileLineCount = merged.dropLast(original.count).utf8.filter { $0 == 10 }.count
        let shiftedDiagnostics = baseline.diagnostics.map { diagnostic in
            KeymapDiagnostic(line: diagnostic.line == 0 ? 0 : diagnostic.line + profileLineCount,
                             message: diagnostic.message)
        }
        #expect(installed.diagnostics == shiftedDiagnostics)
        if original.hasPrefix("command") {
            #expect(installed.keymap.commands.first(where: { $0.name == "Mine" })?.shortcut == "alt+x")
        } else {
            #expect(installed.keymap.builtinOverrides[.toggleFlag] == nil)
            #expect(installed.keymap.builtinOverrides[.newSession] == BuiltinAction.newSession.linuxDefaultChord)
            #expect(installed.keymap.builtinSequences[.newSession] == [try #require(parseKeybind("ctrl+space>c"))])
        }
    }

    @Test func omarchyKeymapUninstallAcceptsAnIgnoredSocket() throws {
        let fixture = try CLIFixture(copyResources: false)
        try fixture.copyKeymapProfile()
        let profile = ["keymap", "--profile", "omarchy", "--socket", fixture.root.appendingPathComponent("unused.sock").path]
        try #require(fixture.run(["integration", "install"] + profile).status == 0)
        let result = try fixture.run(["integration", "uninstall"] + profile)
        #expect(result.status == 0, "\(result.error)")
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("state/config/keymap.conf").path))
    }

    @Test(arguments: ["enable", "status", "disable"])
    func omarchyActionsParse(action: String) throws {
        let command = try AgtermctlLinux.parseAsRoot(["integration", "omarchy", action, "--json"])
        let omarchy = try #require(command as? Integration.Omarchy)
        #expect(omarchy.action.rawValue == action)
        #expect(omarchy.json)
    }

    @Test func omarchyTextReportsConfigAndRefreshRecovery() throws {
        let fixture = try CLIFixture(copyResources: false)
        let config = fixture.home.appendingPathComponent(".config/hypr/hyprland.lua")
        let command = ["integration", "omarchy"]
        let missing = try fixture.run(command + ["status"])
        #expect(missing.status == 0)
        #expect(missing.output.contains("Omarchy terminal tag: unavailable"))
        #expect(missing.output.contains("Hyprland Lua config is missing: \(config.path)"))
        #expect(missing.error.isEmpty)

        let configText = "-- default config\n"
        try fixture.write(configText, to: config)
        let enabled = try fixture.run(command + ["enable"])
        #expect(enabled.status == 0)
        #expect(enabled.output.contains("Omarchy terminal tag: enabled"))
        #expect(enabled.output.contains("Hyprland config: \(config.path)"))
        let module = config.deletingLastPathComponent().appendingPathComponent("agterm-omarchy.lua")
        #expect(enabled.output.contains("Rule module: \(module.path)"))
        let list = fixture.home.appendingPathComponent(".config/xdg-terminals.list")
        #expect(enabled.output.contains("Default terminal list: \(list.path)"))
        #expect(enabled.output.contains("First entry: io.github.melonamin.agterm.desktop"))

        try fixture.write(configText, to: config)
        let refreshed = try fixture.run(command + ["status"])
        #expect(refreshed.status == 0)
        #expect(refreshed.output.contains("Omarchy terminal tag: incomplete"))
        #expect(try fixture.run(command + ["enable"]).output.contains("Omarchy terminal tag: enabled"))
        let disabled = try fixture.run(command + ["disable"])
        #expect(disabled.status == 0)
        #expect(!FileManager.default.fileExists(atPath: list.path))
    }

    @Test func omarchyEnableWarnsWhenPATHSelectsADifferentCLI() throws {
        var installed: [URL] = []
        let fixture = try CLIFixture(copyResources: false) { process, destination in
            try checkExecutableStage(process, destination: destination)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            installed.append(destination)
        }
        try fixture.write("-- user config\n", to: fixture.home.appendingPathComponent(".config/hypr/hyprland.lua"))
        let oldCLI = fixture.home.appendingPathComponent(".local/bin/agtermctl")
        try fixture.writeExecutable("#!/bin/sh\nexit 97\n", to: oldCLI, mode: 0o700)
        #expect(installed == [oldCLI])
        #expect(try FileManager.default.attributesOfItem(atPath: oldCLI.path)[.posixPermissions] as? Int == 0o700)
        let command = ["integration", "omarchy"]
        let path = oldCLI.deletingLastPathComponent().path

        let status = try fixture.run(command + ["status"], path: path)
        #expect(status.status == 0)
        #expect(status.output.contains("Warning:"))
        #expect(status.output.contains(oldCLI.path))
        let enabled = try fixture.run(command + ["enable"], path: path)
        #expect(enabled.status == 0)
        #expect(enabled.error.contains("Warning:"))
        #expect(enabled.error.contains(oldCLI.path))
        #expect(try String(contentsOf: oldCLI, encoding: .utf8) == "#!/bin/sh\nexit 97\n")
    }

    @Test("status accepts the control socket compatibility option")
    func statusParsing() throws {
        let command = try AgtermctlLinux.parseAsRoot([
            "integration", "status", "--json", "--socket", "/tmp/ignored.sock",
        ])
        let status = try #require(command as? Integration.Status)
        #expect(status.socket == "/tmp/ignored.sock")
    }

    @Test("install supports hooks dry-run")
    func hooksDryRunParsing() throws {
        let command = try AgtermctlLinux.parseAsRoot([
            "integration", "install", "hooks", "--dry-run", "--socket", "/tmp/ignored.sock",
        ])
        let install = try #require(command as? Integration.Install)
        #expect(install.integration == "hooks")
        #expect(install.dryRun)
        #expect(install.socket == "/tmp/ignored.sock")
    }

    @Test("install rejects unknown integration")
    func invalidIntegration() throws {
        #expect(throws: Error.self) {
            _ = try AgtermctlLinux.parseAsRoot(["integration", "install", "unknown"])
        }
    }

    @Test("Claude-only CLI activation changes only Claude settings and backup")
    func claudeOnlyProcess() throws {
        let fixture = try CLIFixture()
        try fixture.installAgent("claude")
        let original = "{\"hooks\":{},\"customSetting\":true}\n"
        let settings = ".claude/settings.json"
        let backup = settings + ".bak"
        for path in [".zshrc", ".bashrc", ".config/fish/config.fish", ".codex/config.toml",
                     ".pi/agent/settings.json", ".config/opencode/opencode.json", settings] {
            try fixture.write(path == settings ? original : "fixture for \(path)\n",
                              to: fixture.home.appendingPathComponent(path))
        }
        let before = try fixture.homeSnapshot()
        let install = ["integration", "install", "hooks", "--only", "claude"]
        let result = try fixture.run(install)
        #expect(result.status == 0, Comment(rawValue: result.error))
        let after = try fixture.homeSnapshot()
        #expect(Set(after.keys).subtracting(before.keys) == [backup])
        #expect(after.filter { $0.key != settings && $0.key != backup } == before.filter { $0.key != settings })
        #expect(after[settings] != before[settings])
        #expect(after[backup] == before[settings])
        #expect(try fixture.run(install).status == 0)
        #expect(try fixture.homeSnapshot() == after)

        let uninstall = ["integration", "uninstall", "hooks", "--only", "claude"]
        let removed = try fixture.run(uninstall)
        #expect(removed.status == 0, Comment(rawValue: removed.error))
        let disabled = try fixture.homeSnapshot()
        #expect(disabled.filter { $0.key != settings && $0.key != backup } == before.filter { $0.key != settings })
        #expect(disabled[backup] == before[settings])
        let json = try #require(disabled[settings])
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["customSetting"] as? Bool == true)
        #expect((object["hooks"] as? [String: Any])?.isEmpty == true)
        #expect(try fixture.run(uninstall).status == 0)
        #expect(try fixture.homeSnapshot() == disabled)
    }

    @Test func claudeInstallRefusesMissingOrNonExecutableLauncher() throws {
        let fixture = try CLIFixture()
        try fixture.installAgent("claude")
        let settings = fixture.home.appendingPathComponent(".claude/settings.json")
        try fixture.write("{\"legacy\":true}", to: settings)
        let before = try fixture.homeSnapshot()
        let statusLauncher = try fixture.claudeCLI().deletingLastPathComponent().appendingPathComponent("agterm-agent-status")
        try FileManager.default.removeItem(at: statusLauncher)
        let install = ["integration", "install", "hooks", "--only", "claude"]
        for present in [false, true] {
            if present { try fixture.write("not executable", to: statusLauncher) }
            let result = try fixture.run(install, executable: fixture.claudeCLI(createLauncher: false))
            #expect(result.status != 0)
            #expect(result.error.contains("not executable"))
            #expect(!result.output.contains("OK"))
            #expect(try fixture.homeSnapshot() == before)
        }
    }

    @Test("Claude-only CLI creates the selected profile when Claude is installed")
    func claudeProfileProcess() throws {
        let fixture = try CLIFixture()
        let profile = fixture.home.appendingPathComponent("Claude Profile")
        let install = ["integration", "install", "hooks", "--only", "claude"]
        let missing = try fixture.run(install, claudeConfig: profile)
        #expect(missing.status == 0)
        #expect(missing.output.contains("claude: skipped: not installed"))
        #expect(try fixture.homeSnapshot().isEmpty)

        let settings = profile.appendingPathComponent("settings.json")
        try fixture.installAgent("claude")
        #expect(try fixture.run(install, claudeConfig: profile).status == 0)
        #expect(!FileManager.default.fileExists(atPath: settings.path + ".bak"))
        #expect(try String(contentsOf: settings, encoding: .utf8).contains("PermissionRequest"))
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".claude").path))
    }

    @Test("Claude fixture executables are staged by a child before publication")
    func executablePublication() throws {
        let original = "#!/bin/sh\nexit 1\n"
        let replacement = "#!/bin/sh\nexit 0\n"
        var installed: [String] = []
        let fixture = try CLIFixture(copyResources: false) { process, destination in
            try checkExecutableStage(process, destination: destination)
            let name = destination.lastPathComponent
            if installed.contains(name) {
                #expect(try String(contentsOf: destination, encoding: .utf8) == original)
            } else {
                #expect(!FileManager.default.fileExists(atPath: destination.path))
            }
            installed.append(name)
        }

        let cli = try fixture.claudeCLI()
        let launcher = cli.deletingLastPathComponent().appendingPathComponent("agterm-agent-status")
        #expect(installed.contains(cli.lastPathComponent))
        #expect(installed.contains(launcher.lastPathComponent))
        #expect(FileManager.default.isExecutableFile(atPath: cli.path))
        #expect(FileManager.default.isExecutableFile(atPath: launcher.path))

        let executable = fixture.root.appendingPathComponent("agent-bin/claude")
        try fixture.installAgent("claude", script: original)
        try fixture.installAgent("claude", script: replacement)
        #expect(installed.filter { $0 == executable.lastPathComponent }.count == 2)
        #expect(try String(contentsOf: executable, encoding: .utf8) == replacement)
        #expect(FileManager.default.isExecutableFile(atPath: executable.path))
    }

    private func checkExecutableStage(_ process: Process, destination: URL) throws {
        #expect(process.executableURL?.path == "/usr/bin/install")
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        let staged = URL(fileURLWithPath: try #require(process.arguments?.last))
        #expect(staged.deletingLastPathComponent().path == destination.deletingLastPathComponent().path)
        #expect(staged.path != destination.path)
        #expect(FileManager.default.isExecutableFile(atPath: staged.path))
    }

    @Test("status JSON is stable and independent of the control socket", arguments: [
        (IntegrationState.notInstalled, false), (.notInstalled, true), (.installed, true), (.installed, false),
        (.partial, true), (.conflict, true), (.updateAvailable, true), (.unavailable, true),
    ])
    func statusJSONProcess(state: IntegrationState, agentInstalled: Bool) throws {
        let fixture = try CLIFixture(copyResources: state != .unavailable)
        let install = ["integration", "install", "hooks", "--only", "opencode"]
        if agentInstalled || state == .installed {
            try fixture.installAgent("opencode", script: "#!/bin/sh\necho 1.2.3\n")
        }
        switch state {
        case .installed, .partial, .updateAvailable:
            try #require(try fixture.run(install).status == 0)
        case .conflict, .unavailable:
            try fixture.write("user plugin\n", to: fixture.home.appendingPathComponent(".config/opencode/plugins/agterm-status.js"))
        case .notInstalled:
            break
        }
        if state == .installed, !agentInstalled {
            try FileManager.default.moveItem(at: fixture.root.appendingPathComponent("agent-bin/opencode"),
                                             to: fixture.root.appendingPathComponent("offline-opencode"))
        }
        if state == .partial {
            try #require(try fixture.run(install + ["--opencode-version", "skip"]).status == 0)
        }
        if state == .updateAvailable {
            let source = fixture.resources.appendingPathComponent("agent-status/" + AgentHooksInstall.OpenCode.relativePath(version: .v1))
            let bundled = try String(contentsOf: source, encoding: .utf8)
            try fixture.write(bundled + "\n// updated bundled plugin\n", to: source)
        }

        let result = try fixture.run(["integration", "status", "--json"])
        #expect(result.status == 0)
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let items = try #require(object["items"] as? [[String: Any]])
        #expect(items.count == 8)
        #expect(items.compactMap { $0["kind"] as? String } == [
            "cli", "claude-hooks", "codex-hooks", "pi-hooks", "opencode-plugin", "copilot-hooks", "agy-hooks", "agent-skill",
        ])
        let openCode = try #require(items.first { $0["kind"] as? String == "opencode-plugin" })
        #expect(openCode["state"] as? String == state.rawValue)
        let presence = try #require(openCode["agentInstalled"] as? NSNumber)
        #expect(CFGetTypeID(presence) == CFBooleanGetTypeID())
        #expect(presence.boolValue == agentInstalled)
        #expect(!result.output.contains("socket"))

        let text = try fixture.run(["integration", "status"])
        #expect(text.status == 0)
        #expect(text.output.contains("Pi Extension: Not installed"))
        #expect(text.output.contains("OpenCode Plugin: \(state.label)"))
    }

    @Test func openCodeShimFailureDoesNotBlockOtherHooks() throws {
        let fixture = try CLIFixture()
        try fixture.installAgent("pi")
        try fixture.installAgent("opencode", script: "#!/bin/sh\necho 'mise: opencode is not installed' >&2\nexit 42\n")
        let profile = fixture.home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        let result = try fixture.run(["integration", "install", "hooks"])
        #expect(result.status == 0, Comment(rawValue: result.error))
        #expect(result.output.contains("opencode: skipped: version probe failed"))
        #expect(result.output.contains("--opencode-version skip"))
        #expect(result.output.contains("opencode --version"))
        #expect(result.output.contains("exit status 42"))
        #expect(result.output.contains("mise: opencode is not installed"))
        #expect(!result.output.contains("major version is unknown"))
        #expect(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".pi/agent/extensions/agterm-status.ts").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: profile.path).isEmpty)
    }

    @Test func openCodeSkipPersistsUntilExplicitlyEnabled() throws {
        let fixture = try CLIFixture()
        let marker = fixture.root.appendingPathComponent("opencode-probed")
        try fixture.installAgent("opencode", script: "#!/bin/sh\ntouch '\(marker.path)'\necho 1.2.3\n")
        let install = ["integration", "install", "hooks"]
        let skip = install + ["--only", "opencode", "--opencode-version", "skip"]
        let enable = ["integration", "opencode", "enable"]
        let status = ["integration", "status"]
        let plugin = fixture.home.appendingPathComponent(".config/opencode/plugins/agterm-status.js")
        let preference = fixture.home.appendingPathComponent(".config/agterm/opencode-hooks")
        let backup = preference.appendingPathExtension("bak")
        let fm = FileManager.default

        #expect(try fixture.run(skip + ["--dry-run"]).status == 0)
        #expect(!fm.fileExists(atPath: preference.path))
        #expect(try fixture.run(skip).status == 0)
        #expect(fm.fileExists(atPath: preference.path))
        #expect(try fixture.run(skip).status == 0)
        #expect(try fixture.run(install).status == 0)
        #expect(try fixture.run(install + ["--only", "opencode", "--opencode-version", "v1"]).status == 0)
        #expect(!fm.fileExists(atPath: marker.path))
        #expect(!fm.fileExists(atPath: plugin.path))
        let skipped = try fixture.run(status)
        #expect(skipped.output.contains("OpenCode hook installation is opted out"))
        #expect(!skipped.output.contains("OpenCode major version is unknown"))
        #expect(!fm.fileExists(atPath: marker.path))

        #expect(try fixture.run(enable).status == 0)
        #expect(try fixture.run(enable).status == 0)
        #expect(!fm.fileExists(atPath: marker.path))
        #expect(!fm.fileExists(atPath: preference.path))
        #expect(fm.fileExists(atPath: backup.path))
        #expect(try fixture.run(install).status == 0)
        #expect(fm.fileExists(atPath: marker.path))
        #expect(fm.fileExists(atPath: plugin.path))
        #expect(try fixture.run(status).output.contains("OpenCode Plugin: Installed"))
    }

    @Test func openCodeStatusTracksThePluginInsteadOfTheShim() throws {
        let fixture = try CLIFixture()
        try fixture.installAgent("opencode", script: "#!/bin/sh\necho 'mise: opencode is not installed' >&2\nexit 42\n")
        let profile = fixture.home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let command = ["integration", "status"]

        let missing = try fixture.run(command)
        #expect(missing.status == 0)
        #expect(missing.output.contains("OpenCode Plugin: Not installed"))
        #expect(!missing.output.contains("OpenCode major version is unknown"))
        let removal = try fixture.run(["integration", "uninstall", "hooks", "--only", "opencode", "--dry-run"])
        #expect(removal.status == 0)
        #expect(removal.output.contains("No changes are needed."))

        try FileManager.default.removeItem(at: profile)
        let removed = try fixture.run(command)
        #expect(removed.status == 0)
        #expect(removed.output.contains("OpenCode Plugin: Not installed"))
        #expect(!removed.output.contains(profile.path))
        #expect(!removed.output.contains("OpenCode major version is unknown"))

        try fixture.installAgent("opencode", script: "#!/bin/sh\necho 1.2.3\n")
        let withoutPlugin = try fixture.run(command + ["--json"])
        let snapshot = try JSONDecoder().decode(IntegrationSnapshot.self, from: Data(withoutPlugin.output.utf8))
        #expect(snapshot[.opencodePlugin]?.state == .notInstalled)
        #expect(try fixture.run(command).output.contains("OpenCode Plugin: Not installed"))
    }

    @Test func openCodeEnableBacksUpTheMarkerEvenWhenAnUnrelatedBackupExists() throws {
        let fixture = try CLIFixture()
        let preference = fixture.home.appendingPathComponent(".config/agterm/opencode-hooks")
        let backup = preference.appendingPathExtension("bak")
        let skip = ["integration", "install", "hooks", "--only", "opencode", "--opencode-version", "skip"]
        try #require(try fixture.run(skip).status == 0)
        let contents = try Data(contentsOf: preference)
        let unrelated = Data("unrelated backup\n".utf8)
        try unrelated.write(to: backup)

        let enabled = try fixture.run(["integration", "opencode", "enable"])
        #expect(enabled.status == 0, Comment(rawValue: enabled.output + enabled.error))
        #expect(!FileManager.default.fileExists(atPath: preference.path))
        #expect(try Data(contentsOf: backup) == unrelated)
        let siblings = try FileManager.default.contentsOfDirectory(
            at: preference.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        let freshBackups = siblings.filter { $0.lastPathComponent.hasPrefix(backup.lastPathComponent + ".") }
        #expect(try freshBackups.map { try Data(contentsOf: $0) } == [contents])
    }

    @Test(arguments: [1, 2])
    func openCodeStatusTracksTheDetectedMajorAfterVersionChange(currentMajor: Int) throws {
        let fixture = try CLIFixture()
        let previousMajor = 3 - currentMajor
        let install = ["integration", "install", "hooks", "--only", "opencode"]
        let skip = install + ["--opencode-version", "skip"]
        let status = ["integration", "status", "--json"]
        let profile = fixture.home.appendingPathComponent(".config/opencode/plugins")
        let entrypoints = [1: "agterm-status.js", 2: "agterm-v2/tui.js"]
        let previous = try profile.appendingPathComponent(#require(entrypoints[previousMajor]))
        let current = try profile.appendingPathComponent(#require(entrypoints[currentMajor]))

        try fixture.installAgent("opencode", script: "#!/bin/sh\necho \(previousMajor).1.0\n")
        try #require(try fixture.run(install).status == 0)
        try #require(FileManager.default.fileExists(atPath: previous.path))

        try #require(try fixture.run(skip).status == 0)
        try fixture.installAgent("opencode", script: "#!/bin/sh\necho \(currentMajor).1.0\n")
        let optedOut = try fixture.run(status)
        try #require(optedOut.status == 0)
        let optedOutSnapshot = try JSONDecoder().decode(IntegrationSnapshot.self, from: Data(optedOut.output.utf8))
        let optedOutStatus = try #require(optedOutSnapshot[.opencodePlugin])
        #expect(optedOutStatus.state == .partial)
        #expect(optedOutStatus.path == previous.path)
        #expect(optedOutStatus.detail.contains("compatibility with the current OpenCode major has not been verified"))
        #expect(optedOutStatus.detail.contains("opted out"))
        try #require(try fixture.run(install).status == 0)
        #expect(!FileManager.default.fileExists(atPath: current.path))
        try #require(try fixture.run(["integration", "opencode", "enable"]).status == 0)

        let before = try fixture.run(status)
        try #require(before.status == 0)
        let beforeSnapshot = try JSONDecoder().decode(IntegrationSnapshot.self, from: Data(before.output.utf8))
        #expect(beforeSnapshot[.opencodePlugin]?.state == .notInstalled)
        #expect(beforeSnapshot[.opencodePlugin]?.path != previous.path)

        try #require(try fixture.run(install).status == 0)
        #expect(FileManager.default.fileExists(atPath: previous.path))
        try #require(FileManager.default.fileExists(atPath: current.path))
        let after = try fixture.run(status)
        try #require(after.status == 0)
        let afterSnapshot = try JSONDecoder().decode(IntegrationSnapshot.self, from: Data(after.output.utf8))
        #expect(afterSnapshot[.opencodePlugin]?.state == .installed)
        #expect(afterSnapshot[.opencodePlugin]?.path == current.path)

        try #require(try fixture.run(skip).status == 0)
        let both = try fixture.run(status)
        try #require(both.status == 0)
        let bothSnapshot = try JSONDecoder().decode(IntegrationSnapshot.self, from: Data(both.output.utf8))
        let bothStatus = try #require(bothSnapshot[.opencodePlugin])
        #expect(bothStatus.state == .partial)
        #expect(bothStatus.path?.contains(previous.path) == true)
        #expect(bothStatus.path?.contains(current.path) == true)
    }

    @Test("dry-run JSON previews without mutating HOME")
    func dryRunProcess() throws {
        let fixture = try CLIFixture()
        let result = try fixture.run(["integration", "install", "skill", "--dry-run", "--json"])
        #expect(result.status == 0)
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        #expect(object["kind"] as? String == "skill")
        #expect(object["canApply"] as? Bool == true)
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".claude").path))
    }

    @Test("conflicts, invalid resources, and failed writes have distinct exits")
    func processExitStatuses() throws {
        let conflict = try CLIFixture()
        let skill = conflict.home.appendingPathComponent(".codex/skills/agterm/SKILL.md")
        try conflict.write("unrelated", to: skill)
        let conflictResult = try conflict.run([
            "integration", "install", "skill", "--dry-run", "--json",
        ])
        #expect(conflictResult.status == 2)

        let invalid = try CLIFixture(copyResources: false)
        let invalidResult = try invalid.run(["integration", "install", "skill", "--dry-run"])
        #expect(invalidResult.status == 1)

        let failed = try CLIFixture()
        let homeFile = failed.root.appendingPathComponent("home-file")
        try failed.write("not a directory", to: homeFile)
        let failedResult = try failed.run(["integration", "install", "skill"], home: homeFile)
        #expect(failedResult.status == 4)
    }

    @Test("install applies safe skill targets and reports protected targets")
    func partialConflictProcess() throws {
        let fixture = try CLIFixture()
        try FileManager.default.createDirectory(
            at: fixture.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let protected = fixture.home.appendingPathComponent(".codex/skills/agterm/SKILL.md")
        try fixture.write("user authored", to: protected)

        let result = try fixture.run(["integration", "install", "skill", "--json"])

        #expect(result.status == 2)
        let object = try #require(JSONSerialization.jsonObject(
            with: Data(result.output.utf8)) as? [String: Any])
        #expect((object["conflicts"] as? [String])?.count == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(
            ".claude/skills/agterm/SKILL.md").path))
        #expect(try String(contentsOf: protected, encoding: .utf8) == "user authored")
    }

    @Test("hooks CLI installs Pi into isolated HOME")
    func piHooksProcess() throws {
        let fixture = try CLIFixture()
        try fixture.installAgent("pi")
        let piAgent = fixture.home.appendingPathComponent(".pi/agent", isDirectory: true)

        let result = try fixture.run(["integration", "install", "hooks", "--json"])

        #expect(result.status == 0)
        let extensionURL = piAgent.appendingPathComponent("extensions/agterm-status.ts")
        let extensionContents = try String(contentsOf: extensionURL, encoding: .utf8)
        #expect(extensionContents.contains("// agterm-pi-status-extension"))
        #expect(!FileManager.default.fileExists(atPath: extensionURL.path + ".bak"))
    }
}

private final class CLIFixture {
    struct Result {
        let status: Int32
        let output: String
        let error: String
    }

    let root: URL
    let home: URL
    let resources: URL
    private let didStageExecutable: ((Process, URL) throws -> Void)?

    init(copyResources: Bool = true, didStageExecutable: ((Process, URL) throws -> Void)? = nil) throws {
        self.didStageExecutable = didStageExecutable
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,
                                                                             isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        resources = root.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        if copyResources {
            let root = packageRoot.deletingLastPathComponent()
            try FileManager.default.copyItem(
                at: root.appendingPathComponent("agterm/Resources/agent-status"),
                to: resources.appendingPathComponent("agent-status"))
            try FileManager.default.copyItem(
                at: root.appendingPathComponent("plugins/agterm/skills/agterm"),
                to: resources.appendingPathComponent("agent-skill"))
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func claudeCLI(createLauncher: Bool = true) throws -> URL {
        let cli = root.appendingPathComponent("prefix/lib/agterm/bin/agtermctl")
        if !FileManager.default.fileExists(atPath: cli.path) {
            let source = testProductsDirectory.appendingPathComponent("agtermctl-linux")
            try publishExecutable(from: source, to: cli)
        }
        if createLauncher {
            let launcher = cli.deletingLastPathComponent().appendingPathComponent("agterm-agent-status")
            if !FileManager.default.fileExists(atPath: launcher.path) {
                try writeExecutable("#!/bin/sh\nexit 0\n", to: launcher)
            }
        }
        return cli
    }

    func installAgent(_ name: String, script: String = "#!/bin/sh\nexit 0\n") throws {
        let binary = root.appendingPathComponent("agent-bin/\(name)")
        try writeExecutable(script, to: binary)
    }

    func run(_ arguments: [String], home selectedHome: URL? = nil, path: String = "",
             claudeConfig: URL? = nil, executable: URL? = nil) throws -> Result {
        let process = Process()
        if arguments.suffix(2) == ["--only", "claude"] {
            process.executableURL = try executable ?? claudeCLI()
        } else {
            process.executableURL = testProductsDirectory.appendingPathComponent("agtermctl-linux")
        }
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = (selectedHome ?? home).path
        environment["XDG_CONFIG_HOME"] = nil
        environment["CLAUDE_CONFIG_DIR"] = claudeConfig?.path
        environment["OPENCODE_CONFIG_DIR"] = nil
        environment["CODEX_HOME"] = nil
        environment["SHELL"] = "/bin/sh"
        environment["PATH"] = [root.appendingPathComponent("agent-bin").path, path]
            .filter { !$0.isEmpty }.joined(separator: ":")
        environment["AGTERM_RESOURCE_ROOT"] = resources.path
        environment["AGTERM_STATE_DIR"] = root.appendingPathComponent("state").path
        environment["AGTERM_SOCKET"] = root.appendingPathComponent("missing.sock").path
        process.environment = environment
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        return Result(status: process.terminationStatus,
                      output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                      error: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func homeSnapshot() throws -> [String: Data] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: home.path)
        return try Dictionary(uniqueKeysWithValues: paths.map { path in
            let url = home.appendingPathComponent(path)
            let directory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            return (path, directory ? Data() : try Data(contentsOf: url))
        })
    }

    func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func writeExecutable(_ script: String, to url: URL, mode: Int = 0o755) throws {
        // This input is only ever read by install. Its inode is never executed.
        let source = root.appendingPathComponent("fixture-\(UUID().uuidString).txt")
        defer { _ = unlink(source.path) }
        try Data(script.utf8).write(to: source)
        try publishExecutable(from: source, to: url, mode: mode)
    }

    private func publishExecutable(from source: URL, to url: URL, mode: Int = 0o755) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".fixture-\(UUID().uuidString)")
        defer { _ = unlink(staged.path) }

        // Keep the executable's writer in a separate process. A parallel fork could inherit a
        // writer opened here and cause ETXTBSY until exec, even with O_CLOEXEC.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/install")
        process.arguments = ["-m", String(mode, radix: 8), source.path, staged.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw NSError(domain: "Fixture executable installer", code: Int(process.terminationStatus),
                          userInfo: [NSFilePathErrorKey: url.path])
        }

        try didStageExecutable?(process, url)
        guard rename(staged.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func copyKeymapProfile() throws {
        let source = packageRoot.deletingLastPathComponent().appendingPathComponent("packaging/linux/keymaps")
        try FileManager.default.copyItem(at: source, to: resources.appendingPathComponent("keymaps"))
    }

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var testProductsDirectory: URL {
        URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    }
}
