import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

@Suite("Copilot CLI and Antigravity CLI hooks")
struct IntegrationAgentHooksTests {
    @Test("absent agent homes are unavailable and never created")
    func absentHomes() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let service = fixture.service(path: [])
        #expect(service.status()[.copilotHooks]?.state == .unavailable)
        #expect(service.status()[.agyHooks]?.state == .unavailable)
        #expect(try service.apply(service.planHooks()).succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".copilot").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(".gemini").path))
    }

    @Test("hooks install beside the user's own agy hooks, backed up, and idempotent", arguments: [false, true])
    func installs(agentActivation: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try FileManager.default.createDirectory(at: fixture.home.appendingPathComponent(".copilot"),
                                                withIntermediateDirectories: true)
        let agy = fixture.home.appendingPathComponent(".gemini/config/hooks.json")
        try fixture.write(#"{"mine":{"Stop":[{"type":"command","command":"echo done"}]}}"#, to: agy)
        let service = fixture.service(path: [])
        #expect(service.status()[.copilotHooks]?.state == .notInstalled)
        #expect(service.status()[.agyHooks]?.state == .notInstalled)

        let plan = try agentActivation ? service.planAgentHooks() : service.planHooks()
        #expect(try service.apply(plan).succeeded)
        #expect(service.status(agentActivation: agentActivation)[.copilotHooks]?.state == .installed)
        #expect(service.status(agentActivation: agentActivation)[.agyHooks]?.state == .installed)
        let merged = try String(contentsOf: agy, encoding: .utf8)
        #expect(merged.contains("echo done") && merged.contains(AgentHooksInstall.Agy.wrapperName))
        #expect(FileManager.default.fileExists(atPath: agy.path + ".bak"))
        let copilot = fixture.home.appendingPathComponent(".copilot/hooks/\(AgentHooksInstall.Copilot.fileName)")
        #expect(try String(contentsOf: copilot, encoding: .utf8).contains(AgentHooksInstall.Copilot.wrapperName))
        let repeatPlan = try agentActivation ? service.planAgentHooks() : service.planHooks()
        #expect(repeatPlan.canApply == false)
    }

    @Test(arguments: [false, true])
    func upgradesKeepTheFirstBackup(agentActivation: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let copilot = fixture.home.appendingPathComponent(".copilot/hooks/\(AgentHooksInstall.Copilot.fileName)")
        let agy = fixture.home.appendingPathComponent(".gemini/config/hooks.json")
        let original = "{ \"mine\": {} }\n"
        try fixture.write(original, to: agy, mode: 0o600)
        try FileManager.default.createDirectory(at: copilot.deletingLastPathComponent(), withIntermediateDirectories: true)
        let service = fixture.service(path: [])
        func plan() throws -> IntegrationPlan {
            try agentActivation ? service.planAgentHooks() : service.planHooks()
        }
        try #require(service.apply(plan()).succeeded)
        let currentAgy = try String(contentsOf: agy, encoding: .utf8)
        let currentCopilot = try String(contentsOf: copilot, encoding: .utf8)
        let backup = IntegrationFilesystem.backupURL(forTarget: agy.path)
        #expect(try Data(contentsOf: backup) == Data(original.utf8))

        // Simulate a generated config that still points at the scripts' former location.
        let currentScripts = service.environment.hooksDirectory.path
        let oldAgy = currentAgy.replacingOccurrences(of: currentScripts, with: "/old agterm hooks")
        let oldCopilot = currentCopilot.replacingOccurrences(of: currentScripts, with: "/old agterm hooks")
        try #require(oldAgy != currentAgy && oldCopilot != currentCopilot)
        try fixture.write(oldAgy, to: agy)
        try fixture.write(oldCopilot, to: copilot)
        try #require(service.apply(plan()).succeeded)
        #expect(try Data(contentsOf: agy) == Data(currentAgy.utf8))
        #expect(try Data(contentsOf: copilot) == Data(currentCopilot.utf8))
        #expect(try Data(contentsOf: backup) == Data(original.utf8))
        let copilotBackup = IntegrationFilesystem.backupURL(forTarget: copilot.path)
        #expect(try Data(contentsOf: copilotBackup) == Data(oldCopilot.utf8))
        #expect(try !plan().canApply)
    }

    @Test(arguments: [false, true])
    func reinstallReportsCustomFieldsWithoutChangingTheFile(agentActivation: Bool) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let copilot = fixture.home.appendingPathComponent(".copilot/hooks/\(AgentHooksInstall.Copilot.fileName)")
        let agy = fixture.home.appendingPathComponent(".gemini/config/hooks.json")
        try fixture.write("{}", to: agy)
        try FileManager.default.createDirectory(at: copilot.deletingLastPathComponent(), withIntermediateDirectories: true)
        let service = fixture.service(path: [])
        func plan() throws -> IntegrationPlan {
            try agentActivation ? service.planAgentHooks() : service.planHooks()
        }
        try #require(service.apply(plan()).succeeded)
        let cases: [(IntegrationKind, URL, [(String, String)])] = [
            (.copilotHooks, copilot, [
                (#""timeoutSec" : 5"#, #""timeoutSec" : 17"#),
                ("permission_prompt", "my_permission"),
                (#""timeoutSec" : 5"#, #""timeoutSec" : 5, "cwd" : "/work""#),
            ]),
            (.agyHooks, agy, [
                (#""timeout" : 5"#, #""timeout" : 17"#),
                ("ask_question|ask_permission", "my_tool"),
                (#""timeout" : 5"#, #""timeout" : 5, "cwd" : "/work""#),
            ]),
        ]
        for (kind, file, edits) in cases {
            let current = try String(contentsOf: file, encoding: .utf8)
            for (from, to) in edits {
                let edited = current.replacingOccurrences(of: from, with: to)
                try #require(edited != current)
                try fixture.write(edited, to: file)
                let status = service.status(agentActivation: agentActivation)
                #expect(status[kind]?.state == .conflict)
                let reinstall = try plan()
                #expect(reinstall.conflicts.contains { $0.contains(file.path) })
                if reinstall.canApply { _ = try service.apply(reinstall) }
                #expect(try Data(contentsOf: file) == Data(edited.utf8))
            }
            try fixture.write(current, to: file)
        }
    }

    @Test(arguments: [".copilot/hooks/agterm-status.json", ".gemini/config/hooks.json"])
    func reinstallRefreshesWrappersWithoutRewritingCurrentJSON(hookPath: String) throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let config = fixture.home.appendingPathComponent(hookPath)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = fixture.service(path: [])
        try #require(old.apply(old.planAgentHooks()).succeeded)
        let original = try Data(contentsOf: config)
        let wrapper = old.environment.hooksDirectory.appendingPathComponent(AgentHooksInstall.wrapperName)
        let oldCLI = fixture.bin.appendingPathComponent("agtermctl-linux")
        #expect(try String(contentsOf: wrapper, encoding: .utf8).contains(oldCLI.path))

        let newCLI = fixture.home.appendingPathComponent(".local/bin/agtermctl")
        try FileManager.default.createDirectory(at: newCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: oldCLI, to: newCLI)
        let new = fixture.service(path: [newCLI.deletingLastPathComponent()])
        let repair = try new.planAgentHooks()
        try #require(repair.canApply)
        #expect(!repair.steps.contains { $0.path == config.path })
        try #require(new.apply(repair).succeeded)
        #expect(try Data(contentsOf: config) == original)
        #expect(try String(contentsOf: wrapper, encoding: .utf8).contains(newCLI.path))
        #expect(try !new.planAgentHooks().canApply)
    }

    @Test("files holding foreign or invalid hooks are conflicts and stay untouched")
    func conflicts() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        let copilot = fixture.home.appendingPathComponent(".copilot/hooks/\(AgentHooksInstall.Copilot.fileName)")
        let foreign = #"{"version":1,"hooks":{"agentStop":[{"type":"command","bash":"notify-send done"}]}}"#
        try fixture.write(foreign, to: copilot)
        let agy = fixture.home.appendingPathComponent(".gemini/config/hooks.json")
        try fixture.write("{not json", to: agy)
        let service = fixture.service(path: [])
        #expect(service.status()[.copilotHooks]?.state == .conflict)
        #expect(service.status()[.agyHooks]?.state == .conflict)
        let plan = try service.planHooks()
        #expect(plan.conflicts.contains { $0.contains(copilot.path) })
        #expect(plan.conflicts.contains { $0.contains(agy.path) })
        _ = try? service.apply(plan)
        #expect(try String(contentsOf: copilot, encoding: .utf8) == foreign)
        #expect(try String(contentsOf: agy, encoding: .utf8) == "{not json")
    }

    @Test("a cookbook Copilot hooks file is reported, since it would post statuses twice")
    func cookbookWarning() throws {
        let fixture = try Fixture()
        try fixture.makeHookResources()
        try fixture.write("{\"bash\": \"$HOME/.config/agterm/agent-status/\(AgentHooksInstall.wrapperName) active\"}",
                          to: fixture.home.appendingPathComponent(".copilot/hooks/\(AgentHooksInstall.Copilot.cookbookFileName)"))
        let plan = try fixture.service(path: []).planHooks()
        #expect(plan.warnings.contains { $0.contains(AgentHooksInstall.Copilot.cookbookFileName) })
    }

    @Test("COPILOT_HOME moves the Copilot root")
    func copilotHome() {
        let environment = IntegrationEnvironment.process(environment: ["HOME": "/home/u", "COPILOT_HOME": "/opt/copilot"],
                                                         arguments: ["/usr/bin/agterm-linux"])
        #expect(environment.copilotDirectory.path == "/opt/copilot")
        let defaulted = IntegrationEnvironment.process(environment: ["HOME": "/home/u"], arguments: ["/usr/bin/agterm-linux"])
        #expect(defaulted.copilotDirectory.path == "/home/u/.copilot")
    }
}
