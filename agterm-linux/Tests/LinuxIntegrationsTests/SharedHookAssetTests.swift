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
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appendingPathComponent(AgentHooksInstall.wrapperName),
                                         to: assets.appendingPathComponent(AgentHooksInstall.wrapperName))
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
        let aliased = service.environment.hooksDirectory.appendingPathComponent("codex-notify.sh")
        let original = try sharedHookFixture("codex-notify-v0.3.1.sh")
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
        let target = service.environment.hooksDirectory.appendingPathComponent("shell/integration.sh")
        let original = "# agterm\nmodel = \"default\"\n"
        try fixture.write(original, to: target, mode: 0o640)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)

        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.contains { $0.contains(config.path) && $0.contains(target.path) })
        #expect(!plan.canApply)
        _ = try? service.apply(plan)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: config.path) == target.path)
        #expect((try? Data(contentsOf: config)) == Data(original.utf8))
        #expect(AgentHooksInstall.posixMode(ofFile: target.path) == 0o640)
    }

    @Test(arguments: [".codex/hooks.json", ".claude/settings.json", ".pi/agent/settings.json", ".config/opencode/opencode.jsonc"])
    func sharedRefreshRejectsDefaultConfigAliasesToBundledBytes(relative: String) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home,
            executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [fixture.bin],
            resourceRoot: fixture.resources,
            openCodeConfigDirectory: fixture.root.appendingPathComponent("selected-opencode").path,
            xdgConfigHome: fixture.root.appendingPathComponent("selected-xdg").path,
            probeEnvironment: [
                "CODEX_HOME": fixture.root.appendingPathComponent("selected-codex").path,
                "CLAUDE_CONFIG_DIR": fixture.root.appendingPathComponent("selected-claude").path,
                "PI_CODING_AGENT_DIR": fixture.root.appendingPathComponent("selected-pi").path,
            ]
        ))
        let config = fixture.home.appendingPathComponent(relative)
        let target = service.environment.hooksDirectory.appendingPathComponent("shell/integration.sh")
        let original = "# agterm shell"
        try fixture.write(original, to: target)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)

        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.contains { $0.contains(config.path) && $0.contains(target.path) })
        #expect(!plan.canApply)
        _ = try? service.apply(plan)
        #expect(try Data(contentsOf: config) == Data(original.utf8))
    }

    @Test(arguments: [false, true])
    func sharedRefreshRejectsDanglingDefaultAlias(aliasAtPublication: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home,
            executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [fixture.bin],
            resourceRoot: fixture.resources,
            probeEnvironment: ["CODEX_HOME": fixture.root.appendingPathComponent("selected-codex").path]
        ))
        let config = fixture.home.appendingPathComponent(".codex/config.toml")
        let relativeLink = "../.config/agterm/agent-status/shell/integration.sh"
        let target = service.environment.hooksDirectory.appendingPathComponent("shell/integration.sh")
        func aliasConfig() throws {
            try FileManager.default.createSymbolicLink(atPath: config.path, withDestinationPath: relativeLink)
        }

        if aliasAtPublication {
            let refresh = try #require(service.planAgentHooks(only: .codex).operations.first { $0.changesFilesystem })
            #expect(throws: IntegrationServiceError.self) {
                try IntegrationFilesystem.apply(refresh, hookCheckpoint: { step in
                    if step == .beforePublish { try aliasConfig() }
                })
            }
        } else {
            try aliasConfig()
            let plan = try service.planAgentHooks(only: .codex)
            #expect(plan.conflicts.contains { $0.contains(config.path) && $0.contains(target.path) })
            #expect(!plan.canApply)
        }
        #expect(IntegrationFilesystem.isDanglingSymbolicLink(config))
        #expect(IntegrationFilesystem.itemType(target) == nil)
    }

    @Test(arguments: ["shell/integration.sh", AgentHooksInstall.wrapperName])
    func sharedRefreshRefusesHandEditedBundledScript(relative: String) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let live = service.environment.hooksDirectory
        try #require(service.apply(service.planAgentHooks(only: .codex)).succeeded)
        let target = live.appendingPathComponent(relative)
        let bundled = try String(contentsOf: target, encoding: .utf8)
        let edited = bundled + "\n# local edit\n"
        try fixture.write(edited, to: target, mode: 0o640)

        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.contains { $0.contains(target.path) })
        #expect(!plan.canApply)
        _ = try? service.apply(plan)
        #expect(try Data(contentsOf: target) == Data(edited.utf8))
        #expect(AgentHooksInstall.posixMode(ofFile: target.path) == 0o640)
        #expect(IntegrationFilesystem.itemType(live.appendingPathComponent(".agterm-previous")) == nil)
    }

    @Test(arguments: [false, true])
    func sharedRefreshUpgradesShippedScript(markerlessCurrentAsset: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let live = service.environment.hooksDirectory
        let source = fixture.resources.appendingPathComponent("agent-status")
        let relative = "shell/integration.sh"
        let target = live.appendingPathComponent(relative)
        let original = try sharedHookFixture("integration-linux-v0.33.1.sh")
        try fixture.write(original, to: target, mode: 0o640)
        if markerlessCurrentAsset {
            let fish = "# bundled shell integration\n"
            try fixture.write(fish, to: source.appendingPathComponent("shell/integration.fish"))
            try fixture.write(fish, to: live.appendingPathComponent("shell/integration.fish"))
        }

        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.isEmpty)
        try #require(service.apply(plan).succeeded)
        #expect(try Data(contentsOf: target) == Data(contentsOf: source.appendingPathComponent(relative)))
        let archive = live.appendingPathComponent(".agterm-previous")
        let revisions = try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
        let saved = try #require(revisions.first).appendingPathComponent(relative)
        #expect(try Data(contentsOf: saved) == Data(original.utf8))
        #expect(AgentHooksInstall.posixMode(ofFile: saved.path) == 0o640)
        #expect(try !service.planAgentHooks(only: .codex).canApply)
    }

    @Test func sharedRefreshPreservesEveryPreexistingRegularFile() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let source = fixture.resources.appendingPathComponent("agent-status")
        let live = service.environment.hooksDirectory
        try fixture.write(try sharedHookFixture("integration-linux-v0.33.1.sh"), to: live.appendingPathComponent("shell/integration.sh"))
        let retired = live.appendingPathComponent("codex-notify.sh")
        let original = try sharedHookFixture("codex-notify-v0.3.1.sh")
        try fixture.write(original, to: retired, mode: 0o755)
        let plugin = live.appendingPathComponent(AgentHooksInstall.piExtensionRelativePath)
        try FileManager.default.createDirectory(at: plugin.deletingLastPathComponent(), withIntermediateDirectories: true)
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
            if revision == 2 { try fixture.write("# new bundled script\n", to: source.appendingPathComponent("shell/new.sh")) }
            let plan = try service.planAgentHooks(only: .codex)
            try #require(plan.steps.contains { $0.action == "Replace" && $0.path == live.path })
            try #require(service.apply(plan).succeeded)

            let after = try regularFiles(in: live)
            for (path, data) in before.sorted(by: { $0.key < $1.key }) {
                #expect(after.values.contains(data), "Refresh \(revision) lost the original bytes of \(path)")
            }
            #expect(after["shell/integration.sh"] == Data("# agterm shell".utf8))
            #expect(after["codex-notify.sh"] == Data(original.utf8))
            #expect(try !service.planAgentHooks(only: .codex).canApply)
        }
    }

    @Test func sharedRefreshKeepsDisplacedTreeIfACarriedFileDisappears() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = fixture.service(path: [fixture.bin])
        let live = service.environment.hooksDirectory
        let retired = live.appendingPathComponent("codex-notify.sh")
        let original = try sharedHookFixture("codex-notify-v0.3.1.sh")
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

func sharedHookFixture(_ name: String) throws -> String {
    let fixtures = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    return try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
}
