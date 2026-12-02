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
        let script = try sharedHookFixture("codex-notify-v0.3.1.sh")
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
        try fixture.write("// first backup", to: IntegrationFilesystem.backupURL(forTarget: plugin.path))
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

    @Test(arguments: [false, true])
    func pluginEditAfterRemovalVerificationSurvives(liveNameReused: Bool) throws {
        let fixture = try Fixture()
        let plugin = fixture.home.appendingPathComponent("plugin.js")
        try fixture.write("// installed", to: plugin)
        let target = IntegrationFilesystem.resolvedWriteTarget(plugin)
        let operation = IntegrationOperation.removeFile(
            path: plugin.path, target: target.path, expected: IntegrationFilesystem.fingerprint(plugin),
            expectedBackup: FileFingerprint(value: "missing")
        )
        var conflict: String?
        do {
            _ = try IntegrationFilesystem.apply(operation, hookCheckpoint: { step in
                if step == .removalVerified { try fixture.write("// concurrent edit", to: plugin) }
                if step == .published, liveNameReused { try fixture.write("// second save", to: plugin) }
            })
        } catch let error as IntegrationServiceError {
            conflict = error.localizedDescription
        }
        #expect(conflict != nil)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: fixture.home.path)
            .filter { $0.hasPrefix(".agterm-hooks-removed-") }
        if liveNameReused {
            #expect((try? String(contentsOf: plugin, encoding: .utf8)) == "// second save")
            let sibling = fixture.home.appendingPathComponent(try #require(siblings.first))
            #expect(try String(contentsOf: sibling, encoding: .utf8) == "// concurrent edit")
            #expect(conflict?.contains(sibling.lastPathComponent) == true)
        } else {
            #expect((try? String(contentsOf: plugin, encoding: .utf8)) == "// concurrent edit")
            #expect(siblings.isEmpty)
        }
        #expect(try String(contentsOfFile: target.path + ".bak", encoding: .utf8) == "// installed")
    }

    @Test func codexRefreshKeepsAliasedPiUninstalled() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let assets = service.environment.hooksDirectory
        let bundled = fixture.resources.appendingPathComponent("agent-status")
        let bundledPi = bundled.appendingPathComponent(AgentHooksInstall.piExtensionRelativePath)
        let piContents = try String(contentsOf: bundledPi, encoding: .utf8)
        try fixture.write(piContents + "// agterm-agent-status\n", to: bundledPi, mode: 0o640)
        try FileManager.default.createDirectory(at: assets.deletingLastPathComponent(), withIntermediateDirectories: true)
        try IntegrationFilesystem.installCopy(from: bundled, to: assets)
        let plugin = service.environment.piExtensionFile
        let extensions = plugin.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: extensions.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: extensions, withDestinationURL: assets.appendingPathComponent("pi"))
        let original = try Data(contentsOf: plugin)
        let backup = URL(fileURLWithPath: plugin.path + ".bak")

        try #require(service.apply(service.planAgentHooks(only: .pi, install: false)).succeeded)
        #expect(try Data(contentsOf: backup) == original)
        #expect(!FileManager.default.fileExists(atPath: plugin.path))

        let codex = try service.planAgentHooks(only: .codex)
        #expect(codex.steps.contains { $0.action == "Replace" && $0.path == assets.path })
        #expect(try service.apply(codex).succeeded)
        #expect((try? Data(contentsOf: backup)) == original)
        #expect(AgentHooksInstall.posixMode(ofFile: backup.path) == 0o640)
        #expect(!FileManager.default.fileExists(atPath: plugin.path))
        #expect(IntegrationFilesystem.itemType(extensions) == .typeSymbolicLink)
        #expect(try !service.planAgentHooks(only: .codex).canApply)

        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("pi"), mode: 0o755)
        #expect(try service.apply(service.planAgentHooks(only: .pi)).succeeded)
        #expect(FileManager.default.fileExists(atPath: plugin.path))
        #expect((try? Data(contentsOf: backup)) == original)
        #expect(try !service.planAgentHooks(only: .pi).canApply)
    }

    @Test func strayBackupWithPackageMarkerBlocksAssetRefresh() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let backup = service.environment.hooksDirectory.appendingPathComponent("retired-script.sh.bak")
        try fixture.write("# agterm-agent-status\n", to: backup)
        let plan = try service.planAgentHooks(only: .codex)
        #expect(!plan.canApply)
        #expect(!plan.conflicts.isEmpty)
        #expect(throws: IntegrationServiceError.self) { try service.apply(plan) }
        #expect((try? String(contentsOf: backup, encoding: .utf8)) == "# agterm-agent-status\n")
    }

    @Test func sharedAssetExchangeKeepsBackupWrittenToDisplacedDirectory() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let assets = service.environment.hooksDirectory
        let bundled = fixture.resources.appendingPathComponent("agent-status/\(AgentHooksInstall.wrapperName)")
        let wrapper = assets.appendingPathComponent(AgentHooksInstall.wrapperName)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundled, to: wrapper)
        let plan = try service.planAgentHooks(only: .codex)
        let refresh = try #require(plan.operations.first { $0.changesFilesystem })
        let parent = assets.deletingLastPathComponent()
        var backup: URL?
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(refresh, hookCheckpoint: { step in
                guard step == .published else { return }
                let siblings = try FileManager.default.contentsOfDirectory(atPath: parent.path)
                let oldTree = try #require(siblings.first { $0.hasPrefix(".agent-status.agterm-new-") })
                let path = parent.appendingPathComponent(oldTree).appendingPathComponent("pi/agterm-status.ts.bak")
                try fixture.write("late backup", to: path)
                backup = path
            })
        }
        let path = try #require(backup)
        #expect((try? String(contentsOf: path, encoding: .utf8)) == "late backup")
    }

    @Test(arguments: [false, true])
    func occupiedBackupBlocksCodexActivation(danglingSymlink: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let config = service.environment.codexSettingsFile
        let original = "model = \"test\"\n"
        try fixture.write(original, to: config)
        let backup = URL(fileURLWithPath: config.path + ".bak")
        let missingTarget = config.deletingLastPathComponent().appendingPathComponent("missing")
        if danglingSymlink {
            try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: missingTarget)
        } else {
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        }
        let plan = try service.planAgentHooks(only: .codex)
        #expect(plan.conflicts.contains { $0.contains(backup.lastPathComponent) })
        #expect(!plan.canApply)
        #expect(throws: IntegrationServiceError.self) { try service.apply(plan) }
        #expect(try String(contentsOf: config, encoding: .utf8) == original)
        #expect(!FileManager.default.fileExists(atPath: service.environment.hooksDirectory.path))
        #expect(IntegrationFilesystem.itemType(backup) == (danglingSymlink ? .typeSymbolicLink : .typeDirectory))
    }

    @Test func backupDeletedAfterPreviewBlocksCodexActivation() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\n", to: fixture.bin.appendingPathComponent("codex"), mode: 0o755)
        let service = serviceFor(fixture)
        let config = service.environment.codexSettingsFile
        let original = "model = \"test\"\n"
        try fixture.write(original, to: config)
        let backup = URL(fileURLWithPath: config.path + ".bak")
        try fixture.write("first backup", to: backup)
        let plan = try service.planAgentHooks(only: .codex)
        try #require(plan.canApply)
        try FileManager.default.removeItem(at: backup)

        #expect(throws: IntegrationServiceError.self) { try service.apply(plan) }
        #expect(try String(contentsOf: config, encoding: .utf8) == original)
        #expect(!FileManager.default.fileExists(atPath: service.environment.hooksDirectory.path))
    }

    @Test func pluginEditAtReplacementSurvives() throws {
        let fixture = try Fixture()
        let plugin = fixture.home.appendingPathComponent("plugin.js")
        try fixture.write("// installed", to: plugin)
        let target = IntegrationFilesystem.resolvedWriteTarget(plugin)
        try fixture.write("// first backup", to: IntegrationFilesystem.backupURL(forTarget: target.path))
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
        let duplicateStatus = service.activationStatus(.opencode)
        #expect(duplicateStatus.state == .conflict)
        #expect(duplicateStatus.detail.contains("both the global and override copies"))
        #expect(try service.apply(service.planAgentHooks(only: .opencode, install: false)).succeeded)
        #expect(!FileManager.default.fileExists(atPath: global.path))
        #expect(!FileManager.default.fileExists(atPath: overridePlugin.path))
        #expect(try String(contentsOfFile: global.path + ".bak", encoding: .utf8) == original)
    }

    @Test(arguments: [0, 42])
    func openCodeFailedVersionProbeSkipsActivation(exitStatus: Int) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let executable = fixture.bin.appendingPathComponent("opencode")
        try fixture.write("""
            #!/bin/sh
            echo 'not a version'
            echo 'mise: opencode is not installed' >&2
            yes 'more diagnostics' | head -c 131072 >&2
            exit \(exitStatus)
            """, to: executable, mode: 0o755)
        let service = serviceFor(fixture)
        let plan = try service.planAgentHooks(only: .opencode)
        #expect(!plan.canApply)
        #expect(plan.conflicts.isEmpty)
        let warning = try #require(plan.warnings.first)
        #expect(warning.contains(exitStatus == 0 ? "skipped: unparseable version output" : "skipped: version probe failed"))
        #expect(warning.contains("--opencode-version skip"))
        #expect(warning.contains("opencode --version"))
        #expect(warning.contains("exit status \(exitStatus)"))
        #expect(warning.contains("mise: opencode is not installed"))
        #expect(warning.count < 500)
        if exitStatus == 0 { #expect(warning.contains("did not print a version")) }
    }

    @Test(arguments: [
        ("#!/bin/sh\nexec /bin/sleep 30\n", "version probe timed out", "timed out after 3 seconds"),
        ("#!/nonexistent-agterm-test-interpreter\n", "version probe could not launch", "could not start"),
    ])
    func openCodeProbeReportsTimeoutAndLaunchFailure(script: String, label: String, detail: String) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write(script, to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        let plan = try serviceFor(fixture).planAgentHooks(only: .opencode)
        #expect(!plan.canApply)
        let warning = try #require(plan.warnings.first)
        #expect(warning.contains("opencode: skipped: \(label)"))
        #expect(warning.contains(detail))
        #expect(warning.contains("--opencode-version skip"))
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func openCodeMiseShimIsResolvedWithoutRunningIt(installed: Bool, standalone: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let mise = fixture.bin.appendingPathComponent("mise")
        let sentinel = fixture.root.appendingPathComponent("shim-ran")
        let agent = fixture.root.appendingPathComponent("installed/bin/opencode")
        let whichResult = installed ? "echo '\(agent.path)'" : "echo 'mise: opencode is not installed' >&2; exit 42"
        try fixture.write("""
            #!/bin/sh
            if [ "$*" = 'which opencode' ]; then
                \(whichResult)
            else
                touch '\(sentinel.path)'
                exit 99
            fi
            """, to: mise, mode: 0o755)
        if installed { try fixture.write("#!/bin/sh\necho 1.2.3\n", to: agent, mode: 0o755) }
        try FileManager.default.createSymbolicLink(at: fixture.bin.appendingPathComponent("opencode"), withDestinationURL: mise)

        let secondShim = fixture.root.appendingPathComponent("second-shim/opencode")
        let standaloneAgent = fixture.root.appendingPathComponent("standalone/opencode")
        try FileManager.default.createDirectory(at: secondShim.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: secondShim, withDestinationURL: mise)
        if standalone {
            try fixture.write("#!/bin/sh\necho 1.2.3\n", to: standaloneAgent, mode: 0o755)
        }
        let service = fixture.service(path: [fixture.bin, secondShim.deletingLastPathComponent(), standaloneAgent.deletingLastPathComponent()])
        let plan = try service.planAgentHooks(only: .opencode)
        #expect(plan.canApply == (installed || standalone))
        if standalone {
            #expect(plan.steps.contains { $0.path.hasSuffix("/plugins/agterm-status.js") })
            #expect(!plan.warnings.contains { $0.contains("opencode: skipped") })
        }
        #expect(!FileManager.default.fileExists(atPath: sentinel.path))
        if !installed, !standalone {
            let warning = try #require(plan.warnings.first)
            #expect(warning.contains("skipped: not installed"))
            #expect(warning.contains("--opencode-version skip"))
            #expect(warning.contains("opencode --version"))
            #expect(warning.contains("mise which opencode"))
            #expect(warning.contains("exit status 42"))
            #expect(warning.contains("mise: opencode is not installed"))
        }
        #expect(service.activationStatus(.opencode).agentInstalled == (installed || standalone))
        #expect(!FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test func openCodeActivationStatusReadsPluginOwnershipAndClearsMissingPath() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let service = serviceFor(fixture)
        let profile = fixture.home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let marker = fixture.root.appendingPathComponent("version-probe")
        try fixture.write("#!/bin/sh\ntouch '\(marker.path)'\necho 1.2.3\n",
                          to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        #expect(service.activationStatus(.opencode).state == .notInstalled)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        let plugin = try writeOpenCodePlugin(.v1, in: profile, fixture: fixture)
        #expect(service.activationStatus(.opencode).state == .partial)
        #expect(service.activationStatus(.opencode).detail.contains(AgentHooksInstall.wrapperName))
        #expect(try service.apply(service.planAgentHooks(only: .opencode)).succeeded)
        try FileManager.default.removeItem(at: marker)
        #expect(service.activationStatus(.opencode).state == .installed)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let wrapper = service.environment.hooksDirectory.appendingPathComponent(AgentHooksInstall.wrapperName)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: wrapper.path)
        #expect(service.activationStatus(.opencode).state == .partial)
        try fixture.write("#!/bin/sh\n# unrelated wrapper\n", to: wrapper, mode: 0o755)
        #expect(service.activationStatus(.opencode).state == .conflict)
        try fixture.write(AgentHooksInstall.OpenCode.marker(version: .v1) + "\n// user content\n", to: plugin)
        #expect(service.activationStatus(.opencode).state == .conflict)
        try FileManager.default.removeItem(at: profile)
        try FileManager.default.removeItem(at: marker)
        let removed = service.activationStatus(.opencode)
        #expect(removed.state == .notInstalled)
        #expect(removed.path == nil)
        #expect(!removed.detail.contains("version"))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func openCodeStatusRequiresRepairWhenTheBakedCLIIsGone() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("#!/bin/sh\necho 1.2.3\n", to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        let original = fixture.bin.appendingPathComponent("agtermctl-linux")
        let service = fixture.service(path: [fixture.bin])
        try #require(try service.apply(service.planAgentHooks(only: .opencode)).succeeded)
        #expect(service.activationStatus(.opencode).state == .installed)

        let replacement = fixture.root.appendingPathComponent("agtermctl")
        try FileManager.default.moveItem(at: original, to: replacement)
        #expect(service.activationStatus(.opencode).state == .partial)

        let relocated = fixture.service(path: [fixture.bin], knownTools: [replacement])
        let wrapper = relocated.environment.hooksDirectory.appendingPathComponent(AgentHooksInstall.wrapperName)
        #expect(try String(contentsOf: wrapper, encoding: .utf8).contains(original.path))
        let before = relocated.activationStatus(.opencode)
        #expect(before.state == .updateAvailable)
        #expect(before.detail.contains("agtermctl"))

        let repair = try relocated.planAgentHooks(only: .opencode)
        try #require(repair.canApply)
        try #require(try relocated.apply(repair).succeeded)
        #expect(try String(contentsOf: wrapper, encoding: .utf8).contains(replacement.path))
        #expect(relocated.activationStatus(.opencode).state == .installed)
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
        #expect(service.activationStatus(.opencode).state == .installed)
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
        #expect(service.resolveOpenCodeActivation().version == .v2)
        for version in AgentHooksInstall.OpenCode.Version.allCases {
            let base = fixture.home.appendingPathComponent(".config/opencode")
            let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: base.path, version: version)
            try fixture.write(AgentHooksInstall.OpenCode.marker(version: version) + "\n", to: URL(fileURLWithPath: path))
        }
        try fixture.write("#!/bin/sh\necho 3.0.0\n", to: executable, mode: 0o755)
        #expect(service.resolveOpenCodeActivation().version == nil)
        #expect(serviceFor(fixture).resolveOpenCodeActivation().version == nil)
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
