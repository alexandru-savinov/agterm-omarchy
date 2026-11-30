import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

struct AgentActivationReviewTests {
    @Test(arguments: [IntegrationHookAgent.pi, .codex])
    func assetSwapPreservesLegacyCodexNotify(agent: IntegrationHookAgent) throws {
        struct ActivationInterrupted: Error {}

        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent(agent.rawValue), mode: 0o755)
        let service = serviceFor(fixture)
        let legacy = service.environment.hooksDirectory.appendingPathComponent("codex-notify.sh")
        let script = "#!/bin/sh\n# agterm-agent-status — legacy Codex notify\n"
        try fixture.write(script, to: legacy, mode: 0o755)
        // Pi may be activated from a shell that cannot see another running agent's CODEX_HOME.
        let config = agent == .pi ? fixture.root.appendingPathComponent("alternate-codex/config.toml")
            : service.environment.codexSettingsFile
        let original = "notify = [\"\(legacy.path)\"]\n"
        try fixture.write(original, to: config)

        let plan = try service.planAgentHooks(only: agent)
        if agent == .codex {
            let asset = try #require(plan.operations.first { $0.changesFilesystem })
            #expect(throws: ActivationInterrupted.self) {
                try IntegrationFilesystem.apply(asset, hookCheckpoint: { step in
                    if step == .published { throw ActivationInterrupted() }
                })
            }
        } else {
            #expect(try service.apply(plan).succeeded)
        }
        #expect(try String(contentsOf: config, encoding: .utf8) == original)
        #expect((try? String(contentsOf: legacy, encoding: .utf8)) == script)
        #expect(FileManager.default.isExecutableFile(atPath: legacy.path))
        if agent == .codex {
            #expect(try service.apply(service.planAgentHooks(only: .codex)).succeeded)
            #expect(try !String(contentsOf: config, encoding: .utf8).contains("codex-notify.sh"))
        }
        #expect(try !service.planAgentHooks(only: agent).canApply)
    }

    @Test func pluginEditAtRemovalSurvives() throws {
        let fixture = try Fixture()
        let plugin = fixture.home.appendingPathComponent("plugin.js").resolvingSymlinksInPath()
        try fixture.write("// installed", to: plugin)
        let operation = IntegrationOperation.removeFile(
            path: plugin.path, target: plugin.path, expected: IntegrationFilesystem.fingerprint(plugin), expectedBackup: nil
        )
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, hookCheckpoint: { step in
                guard step == .beforeRemovalVerification else { return }
                try fixture.write("// concurrent edit", to: plugin)
            })
        }
        #expect((try? String(contentsOf: plugin, encoding: .utf8)) == "// concurrent edit")
    }

    @Test func pluginEditAtReplacementSurvives() throws {
        let fixture = try Fixture()
        let plugin = fixture.home.appendingPathComponent("plugin.js")
        try fixture.write("// installed", to: plugin)
        let target = IntegrationFilesystem.resolvedWriteTarget(plugin)
        let operation = IntegrationOperation.writeText(
            path: plugin.path, target: target.path, contents: "// bundled update", backup: false,
            expectedPath: IntegrationFilesystem.fingerprint(plugin), expectedTarget: IntegrationFilesystem.fingerprint(target),
            expectedBackup: nil, protectedWrite: true
        )
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, hookCheckpoint: { step in
                guard step == .beforePublish else { return }
                try fixture.write("// concurrent edit", to: plugin)
            })
        }
        #expect(try String(contentsOf: plugin, encoding: .utf8) == "// concurrent edit")
    }

    @Test(arguments: [IntegrationHookAgent.pi, .opencode])
    func editedPluginSurvivesInstallAndUninstall(agent: IntegrationHookAgent) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\necho 1.2.3\n", to: fixture.bin.appendingPathComponent(agent.rawValue), mode: 0o755)
        let service = serviceFor(fixture)
        let path = agent == .pi ? ".pi/agent/extensions/agterm-status.ts" : ".config/opencode/plugins/agterm-status.js"
        let plugin = fixture.home.appendingPathComponent(path)
        #expect(try service.apply(service.planAgentHooks(only: agent)).succeeded)
        let original = try String(contentsOf: plugin, encoding: .utf8)
        let backup = URL(fileURLWithPath: plugin.path + ".bak")
        try fixture.write(original, to: backup)
        let edited = original + "\n// my local customization\n"
        try fixture.write(edited, to: plugin)

        for install in [true, false] {
            let plan = try service.planAgentHooks(only: agent, install: install)
            #expect(!plan.conflicts.isEmpty)
            _ = try? service.apply(plan)
            #expect((try? String(contentsOf: plugin, encoding: .utf8)) == edited)
            #expect(try String(contentsOf: backup, encoding: .utf8) == original)
            try fixture.write(edited, to: plugin)
        }
    }

    @Test func openCodeKeepsOneV1PluginWithAnOverride() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\necho 1.2.3\n", to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        let shell = fixture.bin.appendingPathComponent("login-shell")
        try fixture.write("#!/bin/sh\nexport OPENCODE_CONFIG_DIR=\"$HOME/other-profile\"\nexec /bin/sh -c \"$2\"\n",
                          to: shell, mode: 0o755)
        let profile = fixture.home.appendingPathComponent("chosen-profile")
        let xdg = fixture.home.appendingPathComponent("xdg")
        let service = serviceFor(fixture, opencode: profile.path, xdg: xdg.path, shell: shell.path)
        let loader = "plugins/agterm-status.js"
        let global = xdg.appendingPathComponent("opencode/\(loader)")
        let original = try String(contentsOf: fixture.resources.appendingPathComponent(
            "agent-status/" + AgentHooksInstall.OpenCode.relativePath(version: .v1)), encoding: .utf8)
        #expect(try service.apply(service.planAgentHooks(only: .opencode)).succeeded)
        #expect(FileManager.default.fileExists(atPath: profile.appendingPathComponent(loader).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("other-profile").path))
        #expect(try service.apply(service.planAgentHooks(only: .opencode, install: false)).succeeded)

        try fixture.write(original, to: global)
        let reuse = try service.planAgentHooks(only: .opencode)
        #expect(reuse.conflicts.isEmpty)
        if reuse.canApply { #expect(try service.apply(reuse).succeeded) }
        #expect(service.activationStatus(.opencode).path == global.path)
        let overridePlugin = profile.appendingPathComponent(loader)
        #expect(!FileManager.default.fileExists(atPath: overridePlugin.path))

        try fixture.write(original, to: overridePlugin)
        let duplicate = try service.planAgentHooks(only: .opencode)
        #expect(!duplicate.canApply)
        #expect(duplicate.conflicts.contains { $0.contains("both the global and override copies") })
        #expect(try service.apply(service.planAgentHooks(only: .opencode, install: false)).succeeded)
        #expect(!FileManager.default.fileExists(atPath: global.path))
        #expect(!FileManager.default.fileExists(atPath: overridePlugin.path))
        #expect(try String(contentsOfFile: global.path + ".bak", encoding: .utf8) == original)
    }

    @Test(arguments: [true, false])
    func openCodeConflictingFallbackRequiresVersionChoice(probe: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write(AgentHooksInstall.OpenCode.marker(version: .v2) + "\nexport {}\n",
                          to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-v2/tui.js"))
        try fixture.write("#!/bin/sh\nexit 1\n", to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        let profile = fixture.home.appendingPathComponent("profile")
        let global = fixture.home.appendingPathComponent(".config/opencode")
        try writeOpenCodePlugin(.v1, in: global, fixture: fixture)
        try writeOpenCodePlugin(.v2, in: profile, fixture: fixture)

        let service = serviceFor(fixture, opencode: profile.path)
        let plan = try service.planAgentHooks(only: .opencode, probeOpenCodeVersion: probe)
        #expect(!plan.canApply)
        #expect(plan.conflicts.contains { $0.contains("choose --opencode-version") })
        let chosen = serviceFor(fixture, opencode: profile.path, version: .v2)
        #expect(try chosen.planAgentHooks(only: .opencode, probeOpenCodeVersion: probe).conflicts.isEmpty)
    }

    @Test func openCodeSymlinkedOverrideReinstallsOneV1Plugin() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\necho 1.2.3\n", to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        let global = fixture.home.appendingPathComponent(".config/opencode")
        let plugin = try writeOpenCodePlugin(.v1, in: global, fixture: fixture)
        let original = try String(contentsOf: plugin, encoding: .utf8)
        let profile = fixture.home.appendingPathComponent("profile")
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: global)
        let service = serviceFor(fixture, opencode: profile.path)

        let reinstall = try service.planAgentHooks(only: .opencode)
        try #require(reinstall.conflicts.isEmpty)
        #expect(try service.apply(reinstall).succeeded)
        #expect(try !service.planAgentHooks(only: .opencode).canApply)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: profile.path) == global.path)
        #expect(try String(contentsOf: plugin, encoding: .utf8) == original)
    }

    @Test func openCodeEmptyOverrideRemovesGlobalV1() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let xdg = fixture.home.appendingPathComponent("xdg")
        let global = xdg.appendingPathComponent("opencode")
        let plugin = try writeOpenCodePlugin(.v1, in: global, fixture: fixture)
        let service = serviceFor(fixture, opencode: "", xdg: xdg.path)

        let removal = try service.planAgentHooks(only: .opencode, install: false)
        #expect(try service.apply(removal).succeeded)
        #expect(!FileManager.default.fileExists(atPath: plugin.path))
        #expect(FileManager.default.fileExists(atPath: plugin.path + ".bak"))
    }

    @discardableResult
    private func writeOpenCodePlugin(_ version: AgentHooksInstall.OpenCode.Version, in directory: URL,
                                     fixture: Fixture) throws -> URL {
        let resource = fixture.resources.appendingPathComponent(
            "agent-status/" + AgentHooksInstall.OpenCode.relativePath(version: version)
        )
        let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: directory.path, version: version)
        let url = URL(fileURLWithPath: path)
        try fixture.write(String(contentsOf: resource, encoding: .utf8), to: url)
        return url
    }

    @Test func openCodeConfirmedMajorTakesPrecedenceOverFallback() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let executable = fixture.bin.appendingPathComponent("opencode")
        let service = serviceFor(fixture, version: .v1)
        try fixture.write("#!/bin/sh\necho 2.1.0\n", to: executable, mode: 0o755)
        #expect(service.resolveOpenCode(forActivation: true).version == .v2)
        for version in AgentHooksInstall.OpenCode.Version.allCases {
            let base = fixture.home.appendingPathComponent(".config/opencode")
            let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: base.path, version: version)
            try fixture.write(AgentHooksInstall.OpenCode.marker(version: version) + "\n", to: URL(fileURLWithPath: path))
        }
        try fixture.write("#!/bin/sh\necho 3.0.0\n", to: executable, mode: 0o755)
        #expect(service.resolveOpenCode(forActivation: true).version == nil)
        #expect(serviceFor(fixture).resolveOpenCode(forActivation: true).version == nil)
    }

    @Test func codexDuplicateExternalHookBlocksInlineInstall() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let command = "'\(service.environment.hooksDirectory.path)/agterm-codex-status.sh' session-start"
        let json = ["hooks": ["SessionStart": [["hooks": [["command": command, "type": "command"]]]]]]
        let external = service.environment.codexSettingsFile.deletingLastPathComponent().appendingPathComponent("hooks.json")
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: external)
        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.contains { $0.contains("hooks.json") })
        #expect(!plan.canApply)
        #expect(try Data(contentsOf: external) == data)
    }

    @Test(arguments: ["hooks", "codex_hooks"])
    func codexDisabledHooksAreNotCurrent(feature: String) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        #expect(try service.apply(service.planAgentHooks(only: .codex)).succeeded)
        let settings = service.environment.codexSettingsFile
        let current = try String(contentsOf: settings, encoding: .utf8)
        let disabled = "[features]\n\(feature) = false\n\n" + current
        try fixture.write(disabled, to: settings)
        let status = service.activationStatus(.codex)
        #expect(status.state != .installed)
        #expect(status.detail.contains("disabled"))
        #expect(try String(contentsOf: settings, encoding: .utf8) == disabled)
    }

    @Test(arguments: [false, true])
    func piActivationUsesConfiguredAgentDirectory(fileURL: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("pi"), mode: 0o755)
        let profile = fixture.home.appendingPathComponent("Pi Profile")
        let service = serviceFor(fixture, pi: fileURL ? profile.absoluteString : profile.path)
        let plugin = profile.appendingPathComponent("extensions/agterm-status.ts")
        let plan = try service.planAgentHooks(only: .pi)
        // Check the destination before applying so the regression cannot write outside the fixture.
        try #require(plan.steps.contains { $0.path == plugin.path })
        #expect(try service.apply(plan).succeeded)
        #expect(service.activationStatus(.pi).path == plugin.path)
        #expect(FileManager.default.fileExists(atPath: plugin.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".pi").path))
        _ = try service.apply(service.planAgentHooks(only: .pi, install: false))
        #expect(!FileManager.default.fileExists(atPath: plugin.path))
    }

    private func serviceFor(
        _ fixture: Fixture, pi: String = "", opencode: String? = nil, xdg: String? = nil,
        shell: String = "/bin/sh", version: AgentHooksInstall.OpenCode.Version? = nil
    ) -> IntegrationService {
        IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home, executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [fixture.bin], resourceRoot: fixture.resources,
            openCodeConfigDirectory: opencode, xdgConfigHome: xdg,
            probeEnvironment: ["HOME": fixture.home.path, "SHELL": shell, "PI_CODING_AGENT_DIR": pi]
        ), openCodeVersion: version)
    }
}
