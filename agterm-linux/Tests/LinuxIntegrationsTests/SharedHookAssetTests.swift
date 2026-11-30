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

    @Test func sharedRefreshPreservesDefaultCodexConfigWithAnotherProfileSelected() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let selectedProfile = fixture.root.appendingPathComponent("selected-codex")
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home,
            executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [fixture.bin],
            resourceRoot: fixture.resources,
            probeEnvironment: ["HOME": fixture.home.path, "CODEX_HOME": selectedProfile.path]
        ))
        try fixture.write("model = \"selected\"\n", to: service.environment.codexSettingsFile)
        let config = fixture.home.appendingPathComponent(".codex/config.toml")
        let target = service.environment.hooksDirectory.appendingPathComponent("retired-notifier.sh")
        let original = "#!/bin/sh\n# agterm-agent-status\nmodel = \"default\"\n"
        try fixture.write(original, to: target, mode: 0o640)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)

        let plan = try service.planAgentHooks(only: .codex)
        try #require(plan.steps.contains { $0.action == "Replace" && $0.path == service.environment.hooksDirectory.path })
        try #require(service.apply(plan).succeeded)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: config.path) == target.path)
        #expect((try? Data(contentsOf: config)) == Data(original.utf8))
        #expect(AgentHooksInstall.posixMode(ofFile: target.path) == 0o640)
        #expect(try !service.planAgentHooks(only: .codex).canApply)
    }

    @Test func sharedRefreshPreservesEveryPreexistingRegularFile() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let source = fixture.resources.appendingPathComponent("agent-status")
        let live = service.environment.hooksDirectory
        try FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        try IntegrationFilesystem.installCopy(from: source, to: live)
        try fixture.write("#!/bin/sh\n# agterm old wrapper\n", to: live.appendingPathComponent(AgentHooksInstall.wrapperName))
        try fixture.write("# agterm old shell integration", to: live.appendingPathComponent("shell/integration.sh"))
        try fixture.write("#!/bin/sh\n# agterm-agent-status retired helper\n", to: live.appendingPathComponent("retired.sh"))
        try fixture.write("# agterm-agent-status old notifier\n", to: live.appendingPathComponent("codex-notify.sh"))
        let plugin = live.appendingPathComponent(AgentHooksInstall.piExtensionRelativePath)
        try Data([0x00, 0xFF, 0x01]).write(to: IntegrationFilesystem.backupURL(forTarget: plugin.path), options: .atomic)

        func regularFiles(in directory: URL) throws -> [String: Data] {
            var result: [String: Data] = [:]
            for relative in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
                let item = directory.appendingPathComponent(relative)
                if IntegrationFilesystem.itemType(item) == .typeRegular {
                    result[relative] = try Data(contentsOf: item)
                }
            }
            return result
        }

        for revision in 1...2 {
            let before = try regularFiles(in: live)
            let updatedShell = "# agterm shell revision \(revision)"
            try fixture.write(updatedShell, to: source.appendingPathComponent("shell/integration.sh"))
            let plan = try service.planAgentHooks(only: .codex)
            try #require(plan.steps.contains { $0.action == "Replace" && $0.path == live.path })
            try #require(service.apply(plan).succeeded)

            let after = try regularFiles(in: live)
            for (path, data) in before.sorted(by: { $0.key < $1.key }) {
                #expect(after.values.contains(data), "Refresh \(revision) lost the original bytes of \(path)")
            }
            #expect(after["shell/integration.sh"] == Data(updatedShell.utf8))
            #expect(try !service.planAgentHooks(only: .codex).canApply)
        }
    }

    @Test func sharedRefreshKeepsDisplacedTreeIfACarriedFileDisappears() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let live = service.environment.hooksDirectory
        let retired = live.appendingPathComponent("retired.sh")
        let original = "#!/bin/sh\n# agterm-agent-status retired helper\n"
        try fixture.write(original, to: retired)
        let plan = try service.planAgentHooks(only: .codex)
        let refresh = try #require(plan.operations.first { $0.changesFilesystem })
        let fm = FileManager.default
        let parent = live.deletingLastPathComponent()
        var displaced: URL?
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(refresh, hookCheckpoint: { step in
                guard step == .published else { return }
                let entries = try fm.contentsOfDirectory(atPath: parent.path)
                let oldName = try #require(entries.first { $0.hasPrefix(".agent-status.agterm-new-") })
                displaced = parent.appendingPathComponent(oldName).appendingPathComponent(retired.lastPathComponent)
                if fm.fileExists(atPath: retired.path) { try fm.removeItem(at: retired) }
            })
        }
        let saved = try #require(displaced)
        #expect((try? Data(contentsOf: saved)) == Data(original.utf8))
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
