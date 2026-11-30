import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations

@Suite("Omarchy keymap integration")
struct OmarchyKeymapTests {
    @Test(arguments: ["create", "replace", "remove"])
    func omarchyKeymapConcurrentSaveIsPreserved(action: String) throws {
        let fixture = try KeymapFixture()
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        if action == "remove" {
            try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
        } else if action == "replace" {
            try FileManager.default.createDirectory(at: fixture.config, withIntermediateDirectories: false)
            try "# original keymap\n".write(to: path, atomically: true, encoding: .utf8)
        }
        let plan = try fixture.plan(install: action != "remove")
        let operation = try #require(plan.operations.first)
        let edit = "# saved by the editor\n"

        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, beforeMutation: {
                try edit.write(to: path, atomically: true, encoding: .utf8)
            })
        }
        #expect(try String(contentsOf: path, encoding: .utf8) == edit)
    }

    @Test func omarchyKeymapLegacyHeaderCanRemoveOnlyTheManagedBlock() throws {
        let fixture = try KeymapFixture()
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
        let managed = try String(contentsOf: path, encoding: .utf8)
        let body = managed.components(separatedBy: "\n").dropFirst().dropLast(2).joined(separator: "\n") + "\n"
        var legacy = StableDigest()
        legacy.add(body)
        let original = "# >>> agterm keymap profile omarchy new \(legacy.hex) >>>\n"
            + body + "# <<< agterm keymap profile omarchy <<<\n"
        try original.write(to: path, atomically: true, encoding: .utf8)

        let plan = try fixture.plan(install: false)
        try #require(fixture.service.apply(plan).succeeded)
        #expect(try Data(contentsOf: path).isEmpty)
        let backup = URL(fileURLWithPath: try #require(plan.steps.first?.path))
        #expect(try String(contentsOf: backup, encoding: .utf8) == original)
    }

    @Test(arguments: [true, false])
    func omarchyKeymapRetargetedConfigDirectoryRefusesApply(install: Bool) throws {
        let fixture = try KeymapFixture()
        let first = fixture.root.appendingPathComponent("first")
        let second = fixture.root.appendingPathComponent("second")
        let fm = FileManager.default
        for directory in [first, second] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        try fm.createSymbolicLink(at: fixture.config, withDestinationURL: first)
        let firstKeymap = ConfigPaths.keymapPath(configDirectory: first)
        let secondKeymap = ConfigPaths.keymapPath(configDirectory: second)
        if !install {
            try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
            try fm.copyItem(at: firstKeymap, to: secondKeymap)
        }
        let contents = try? Data(contentsOf: firstKeymap)
        let plan = try fixture.plan(install: install)
        try fm.removeItem(at: fixture.config)
        try fm.createSymbolicLink(at: fixture.config, withDestinationURL: second)

        #expect(throws: IntegrationServiceError.self) { try fixture.service.apply(plan) }
        #expect((try? Data(contentsOf: firstKeymap)) == contents)
        #expect((try? Data(contentsOf: secondKeymap)) == contents)
    }

    @Test func omarchyKeymapUsesTheSettingsForTheBuildConfiguration() throws {
        let fixture = try KeymapFixture()
        let live = fixture.root.appendingPathComponent("agterm")
        let debug = fixture.root.appendingPathComponent("agterm-debug")
        let liveConfig = fixture.root.appendingPathComponent("live-config")
        let debugConfig = fixture.root.appendingPathComponent("debug-config")
        for (state, config) in [(live, liveConfig), (debug, debugConfig)] {
            var settings = AppSettings()
            settings.configDirectory = config.path
            try SettingsStore(directory: state).save(settings)
        }
        let plan = try fixture.service.planOmarchyKeymap(install: true, liveDirectory: live)
        #if DEBUG
        let expected = debugConfig
        #else
        let expected = liveConfig
        #endif
        #expect(plan.steps.last?.path == ConfigPaths.keymapPath(configDirectory: expected).path)
        #expect(!FileManager.default.fileExists(atPath: liveConfig.path))
        #expect(!FileManager.default.fileExists(atPath: debugConfig.path))
    }
}

private final class KeymapFixture {
    let root: URL
    let config: URL
    let service: IntegrationService

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        config = root.appendingPathComponent("config", isDirectory: true)
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        service = IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: root,
            executableURL: root.appendingPathComponent("agtermctl-linux"),
            pathDirectories: [],
            resourceRoot: checkout.appendingPathComponent("packaging/linux")
        ))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func plan(install: Bool) throws -> IntegrationPlan {
        try service.planOmarchyKeymap(install: install, configDirectory: config)
    }
}
