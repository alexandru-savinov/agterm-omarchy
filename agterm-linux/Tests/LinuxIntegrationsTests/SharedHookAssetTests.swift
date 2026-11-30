import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

struct SharedHookAssetTests {
    @Test(arguments: ["pi", "opencode-v1", "opencode-v2"], [false, true])
    func aliasedPluginUsesProtectedInstall(loader: String, existing: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let service = fixture.service(path: [fixture.bin])
        let assets = service.environment.hooksDirectory
        let source = fixture.resources.appendingPathComponent("agent-status")
        let agent: IntegrationHookAgent = loader == "pi" ? .pi : .opencode
        let version: AgentHooksInstall.OpenCode.Version = loader == "opencode-v2" ? .v2 : .v1
        let relative = agent == .pi ? AgentHooksInstall.piExtensionRelativePath
            : AgentHooksInstall.OpenCode.relativePath(version: version)
        let marker = agent == .pi ? AgentHooksInstall.piExtensionMarker : AgentHooksInstall.OpenCode.marker(version: version)
        let bundled = marker + "\n// bundled plugin\n"
        let original = LifecyclePlugin.seal(marker + "\n// older managed plugin\n")
        let installed = assets.appendingPathComponent(relative)
        let backup = IntegrationFilesystem.backupURL(forTarget: installed.path)
        let profile = agent == .pi ? service.environment.piExtensionFile.deletingLastPathComponent()
            : fixture.home.appendingPathComponent(".config/opencode/plugins")
        let versionReply = version == .v2 ? "echo 2.0.0\n" : "echo 1.0.0\n"
        try fixture.write(bundled, to: source.appendingPathComponent(relative))
        try fixture.write("#!/bin/sh\n" + versionReply, to: fixture.bin.appendingPathComponent(agent.rawValue), mode: 0o755)
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        try fixture.write("# agterm old wrapper\n", to: assets.appendingPathComponent("agterm-agent-status.sh"))
        let pluginDirectory = assets.appendingPathComponent(agent == .pi ? "pi" : "opencode")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: pluginDirectory)
        if existing { try fixture.write(original, to: installed, mode: 0o640) }
        #expect(IntegrationFilesystem.itemType(backup) == nil)

        let result = try service.apply(service.planAgentHooks(only: agent))
        #expect(result.succeeded)
        let retry = try service.planAgentHooks(only: agent)
        #expect(retry.conflicts.isEmpty)
        #expect(!retry.canApply)
        if retry.canApply { _ = try service.apply(retry) }
        #expect(try String(contentsOf: installed, encoding: .utf8) == LifecyclePlugin.seal(bundled))
        if existing {
            #expect((try? Data(contentsOf: backup)) == Data(original.utf8))
            #expect(AgentHooksInstall.posixMode(ofFile: backup.path) == 0o640)
        } else {
            #expect(IntegrationFilesystem.itemType(backup) == nil)
        }
        #expect(IntegrationFilesystem.itemType(profile) == .typeSymbolicLink)
    }

    @Test func codexRefreshKeepsUnbackedPluginForItsOwnInstaller() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let installed = service.environment.hooksDirectory.appendingPathComponent(AgentHooksInstall.piExtensionRelativePath)
        let original = LifecyclePlugin.seal(AgentHooksInstall.piExtensionMarker + "\n// older managed plugin\n")
        try fixture.write(original, to: installed, mode: 0o640)

        #expect(try service.apply(service.planAgentHooks(only: .codex)).succeeded)
        #expect(try Data(contentsOf: installed) == Data(original.utf8))
        #expect(AgentHooksInstall.posixMode(ofFile: installed.path) == 0o640)
        #expect(IntegrationFilesystem.itemType(IntegrationFilesystem.backupURL(forTarget: installed.path)) == nil)
        #expect(try !service.planAgentHooks(only: .codex).canApply)
    }

    @Test(arguments: [false, true])
    func sharedRefreshLeavesAliasedCodexConfigurationUntouched(aliasAtPublication: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let config = service.environment.codexSettingsFile
        let aliased = service.environment.hooksDirectory.appendingPathComponent("retired-notifier.sh")
        let original = "#!/bin/sh\n# agterm-agent-status\nmodel = \"test\"\n"
        try fixture.write(original, to: aliased)
        func aliasConfig() throws {
            try FileManager.default.createSymbolicLink(at: config, withDestinationURL: aliased)
        }

        if aliasAtPublication {
            let plan = try service.planAgentHooks(only: .codex)
            let refresh = try #require(plan.operations.first { $0.changesFilesystem })
            #expect(throws: IntegrationServiceError.self) {
                try IntegrationFilesystem.apply(refresh, hookCheckpoint: { step in
                    if step == .beforePublish { try aliasConfig() }
                })
            }
        } else {
            try aliasConfig()
            let plan = try service.planAgentHooks(only: .codex)
            #expect(plan.conflicts.contains { $0.contains(config.path) })
            #expect(!plan.canApply)
            _ = try? service.apply(plan)
        }
        #expect((try? Data(contentsOf: config)) == Data(original.utf8))
        #expect(IntegrationFilesystem.itemType(config) == .typeSymbolicLink)
    }

    @Test func markerDoesNotMakeAnUnseenProfileARetiredScript() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let config = service.environment.hooksDirectory.appendingPathComponent("config.toml")
        let original = "# agterm-agent-status\nmodel = \"test\"\n"
        try fixture.write(original, to: config)

        let plan = try service.planAgentHooks(only: .codex)
        #expect(!plan.conflicts.isEmpty)
        #expect(!plan.canApply)
        _ = try? service.apply(plan)
        #expect((try? Data(contentsOf: config)) == Data(original.utf8))
    }
}
