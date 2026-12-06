import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

@Suite("Linux OpenCode major selection")
struct OpenCodeV2IntegrationTests {
    @Test("login-shell profiles drive installation and remain visible after opt-out")
    func loginEnvironment() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let base = fixture.root.appendingPathComponent("opencode-login")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let preference = fixture.home.appendingPathComponent(".config/agterm/opencode-hooks")
        let versionProbeAfterOptOut = fixture.root.appendingPathComponent("probe-after-opt-out")
        try fixture.write("""
            #!/bin/sh
            if [ -f \(CommandRestore.shellQuotedLine([preference.path])) ]; then
                touch \(CommandRestore.shellQuotedLine([versionProbeAfterOptOut.path]))
            fi
            printf '2.1.0\\n'
            """, to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        try fixture.write("export PATH=\(CommandRestore.shellQuotedLine([fixture.bin.path])):$PATH\n"
                          + "export OPENCODE_CONFIG_DIR=\(CommandRestore.shellQuotedLine([base.path]))\n",
                          to: fixture.home.appendingPathComponent(".zshrc"))
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home, executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [], resourceRoot: fixture.resources,
            probeEnvironment: ["HOME": fixture.home.path, "SHELL": "/bin/zsh"]))
        #expect(service.detectedOpenCodeVersion() == .v2)
        #expect(service.openCodeConfigurationDirectory?.path == base.path)
        let marker = AgentHooksInstall.OpenCode.marker(version: .v2)
        try fixture.write("\(marker)\nnew\n", to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-v2/tui.js"))
        #expect(try service.apply(service.planHooks()).succeeded)
        let plugin = base.appendingPathComponent("plugins/agterm-v2/tui.js")
        #expect(service.status()[.opencodePlugin]?.state == .installed)
        #expect(try service.apply(service.planOpenCodePreference(skip: true)).succeeded)
        let status = service.status()[.opencodePlugin]
        #expect(status?.state == .partial)
        #expect(status?.path == plugin.path)
        #expect(status?.detail.contains("opted out") == true)
        #expect(!FileManager.default.fileExists(atPath: versionProbeAfterOptOut.path))
    }

    @Test(arguments: [true, false])
    func loginShellUsesMiseLookupWithoutExecutingShim(installed: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let marker = AgentHooksInstall.OpenCode.marker(version: .v2)
        try fixture.write("\(marker)\nexport {}\n",
                          to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-v2/tui.js"))
        let base = fixture.root.appendingPathComponent("opencode-login")
        let mise = fixture.bin.appendingPathComponent("mise")
        let agent = fixture.root.appendingPathComponent("installed-opencode")
        let shimRan = fixture.root.appendingPathComponent("shim-ran")
        let lookup = installed ? "printf '%s\\n' \(CommandRestore.shellQuotedLine([agent.path]))" : "exit 42"
        try fixture.write("""
            #!/bin/sh
            if [ "$*" = "which opencode" ]; then
                [ "$MISE_AUTO_INSTALL" = false ] && [ "$MISE_NOT_FOUND_AUTO_INSTALL" = false ] || exit 1
                [ "$PWD" = \(CommandRestore.shellQuotedLine([base.path])) ] && [ "$MISE_TEST_CONTEXT" = login ] || exit 1
                \(lookup)
            else
                touch \(CommandRestore.shellQuotedLine([shimRan.path]))
                exit 99
            fi
            """, to: mise, mode: 0o755)
        try fixture.write("#!/bin/sh\necho 2.1.0\n", to: agent, mode: 0o755)
        try FileManager.default.createSymbolicLink(at: fixture.bin.appendingPathComponent("opencode"), withDestinationURL: mise)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try fixture.write("""
            export PATH=\(CommandRestore.shellQuotedLine([fixture.bin.path])):$PATH
            export OPENCODE_CONFIG_DIR=\(CommandRestore.shellQuotedLine([base.path]))
            export MISE_TEST_CONTEXT=login
            cd \(CommandRestore.shellQuotedLine([base.path]))
            """, to: fixture.home.appendingPathComponent(".zshrc"))
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home, executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [], resourceRoot: fixture.resources,
            probeEnvironment: ["HOME": fixture.home.path, "SHELL": "/bin/zsh"]))

        #expect(service.detectedOpenCodeVersion() == (installed ? .v2 : nil))
        #expect(service.openCodeConfigurationDirectory?.path == base.path)
        #expect(service.needsOpenCodeVersionChoice == !installed)
        #expect(service.status()[.opencodePlugin]?.state == .notInstalled)
        let plan = try service.planHooks()
        #expect(plan.steps.contains { $0.path.hasSuffix("agterm-v2/tui.js") } == installed)
        #expect(!FileManager.default.fileExists(atPath: shimRan.path))
    }

    @Test("an explicitly empty v2 override never falls back to another directory")
    func emptyOverride() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("user-owned", to: fixture.home.appendingPathComponent(".config/opencode/plugins/agterm-v2/tui.js"))
        let service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: fixture.home, executableURL: fixture.bin.appendingPathComponent("agterm-linux"),
            pathDirectories: [], resourceRoot: fixture.resources, openCodeConfigDirectory: ""), openCodeVersion: .v2)
        #expect(service.openCodeConfigurationDirectory == nil)
        #expect(service.status()[.opencodePlugin]?.state == .unavailable)
        #expect(!service.needsOpenCodeVersionChoice)
        let unknown = IntegrationService(environment: service.environment)
        #expect(unknown.needsOpenCodeVersionChoice)
        #expect(!(try service.planHooks()).steps.contains { $0.path.contains("opencode") })
    }

    @Test("real version probe selects v2 and installs its entrypoint idempotently")
    func detectedV2() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let marker = AgentHooksInstall.OpenCode.marker(version: .v2)
        try fixture.write("\(marker)\nexport default () => {}\n",
                          to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-v2/tui.js"))
        try fixture.write("#!/bin/sh\nprintf '2.1.0\\n'\n", to: fixture.bin.appendingPathComponent("opencode"), mode: 0o755)
        // The system login profile can prepend a real OpenCode installation to the fixture PATH.
        try fixture.write("export PATH=\(CommandRestore.shellQuotedLine([fixture.bin.path])):$PATH\n",
                          to: fixture.home.appendingPathComponent(".zshrc"))
        let base = fixture.home.appendingPathComponent(".config/opencode")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let service = fixture.service(path: [fixture.bin])
        #expect(service.detectedOpenCodeVersion() == .v2)
        #expect(try service.apply(service.planHooks()).succeeded)
        #expect(service.status()[.opencodePlugin]?.state == .installed)
        #expect(try String(contentsOf: base.appendingPathComponent("plugins/agterm-v2/tui.js"), encoding: .utf8).contains(marker))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("plugins/agterm-status.js").path))
        #expect(!(try service.planHooks()).steps.contains { $0.path.hasSuffix("agterm-v2/tui.js") })
    }

    @Test("unknown major skips without replacing user plugins; existing managed v2 can update offline")
    func unknownAndOffline() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let path = fixture.home.appendingPathComponent(".config/opencode/plugins/agterm-v2/tui.js")
        try fixture.write("// my plugin\n", to: path)
        let service = fixture.service(path: [])
        #expect(service.detectedOpenCodeVersion() == nil)
        let plan = try service.planHooks()
        #expect(plan.warnings.contains { $0.contains("major version is unknown") })
        _ = try service.apply(plan)
        #expect(try String(contentsOf: path, encoding: .utf8) == "// my plugin\n")
        let marker = AgentHooksInstall.OpenCode.marker(version: .v2)
        try fixture.write(LifecyclePlugin.seal("\(marker)\nold\n"), to: path)
        try fixture.write("\(marker)\nnew\n", to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-v2/tui.js"))
        #expect(service.detectedOpenCodeVersion() == .v2)
        #expect(try service.apply(service.planHooks()).succeeded)
        #expect(try String(contentsOf: path, encoding: .utf8) == LifecyclePlugin.seal("\(marker)\nnew\n"))
    }
}
