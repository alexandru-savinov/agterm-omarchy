import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

@Suite("OpenCode Linux integration")
struct OpenCodeIntegrationTests {
    @Test("plugin installs, updates, and is idempotent")
    func pluginInstall() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try FileManager.default.createDirectory(
            at: fixture.home.appendingPathComponent(".config/opencode"),
            withIntermediateDirectories: true
        )
        let service = IntegrationService(environment: fixture.service(path: []).environment, openCodeVersion: .v1)
        #expect(service.status()[.opencodePlugin]?.state == .notInstalled)
        #expect(try service.apply(service.planHooks()).succeeded)
        #expect(service.status()[.opencodePlugin]?.state == .installed)

        let plugin = fixture.home.appendingPathComponent(
            ".config/opencode/plugins/agterm-status.js")
        try fixture.write(
            "\(AgentHooksInstall.opencodePluginMarker)\nexport const AgtermStatusPlugin = async () => ({ updated: true })\n",
            to: fixture.resources.appendingPathComponent("agent-status/opencode/agterm-status.js"))
        #expect(service.status()[.opencodePlugin]?.state == .updateAvailable)
        #expect(try service.apply(service.planHooks()).succeeded)
        #expect(service.status()[.opencodePlugin]?.state == .installed)
        #expect(!(try service.planHooks()).steps.contains { $0.path == plugin.path })
    }

    @Test("Settings updates and reports a managed plugin behind a file symlink")
    func symlinkedPluginStatus() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let plugin = fixture.home.appendingPathComponent(".config/opencode/plugins/agterm-status.js")
        let target = plugin.deletingLastPathComponent().appendingPathComponent("managed/actual.js")
        let old = LifecyclePlugin.seal("\(AgentHooksInstall.opencodePluginMarker)\n// old\n")
        try fixture.write(old, to: target)
        try FileManager.default.createSymbolicLink(atPath: plugin.path, withDestinationPath: "managed/actual.js")
        let service = IntegrationService(environment: fixture.service(path: []).environment, openCodeVersion: .v1)

        #expect(try service.apply(service.planHooks()).succeeded)
        let status = service.status()[.opencodePlugin]
        #expect(status?.state == .installed)
        #expect(status?.path == plugin.path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: plugin.path) == "managed/actual.js")
        #expect(try String(contentsOfFile: target.path + ".bak", encoding: .utf8) == old)
        #expect(!(try service.planHooks()).steps.contains { $0.path == plugin.path })
        #expect(service.status(agentActivation: true)[.opencodePlugin]?.state == .conflict)
    }

    @Test("user-owned plugin is preserved")
    func userOwnedPlugin() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let plugin = fixture.home.appendingPathComponent(
            ".config/opencode/plugins/agterm-status.js")
        try fixture.write("export const Mine = async () => ({})\n", to: plugin)
        let service = IntegrationService(environment: fixture.service(path: []).environment, openCodeVersion: .v1)
        #expect(service.status()[.opencodePlugin]?.state == .conflict)
        let plan = try service.planHooks()
        #expect(plan.conflicts.contains { $0.contains("user-owned") && $0.contains("opencode") })
        _ = try service.apply(plan)
        #expect(try String(contentsOf: plugin, encoding: .utf8)
            == "export const Mine = async () => ({})\n")
    }
}
