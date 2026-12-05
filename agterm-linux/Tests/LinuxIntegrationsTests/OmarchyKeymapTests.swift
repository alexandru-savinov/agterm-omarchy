import Foundation
import Testing
import agtermCore
@testable import LinuxIntegrations
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

@Suite("Omarchy keymap integration")
struct OmarchyKeymapTests {
    @Test(arguments: [
        "map ctrl+shift+t new_session\nmap cmd+n toggle_flag",
        "map cmd+n toggle_flag\nmap ctrl+shift+t new_session",
    ])
    func omarchyKeymapExplicitLinuxDefaultFreesMacDefault(text: String) {
        let (keymap, diagnostics) = parseLinuxKeymap(text)

        #expect(diagnostics.isEmpty)
        #expect(keymap.builtinOverrides[.newSession] == Chord(mods: [.control, .shift], key: "t"))
        #expect(keymap.builtinOverrides[.toggleFlag] == Chord(mods: [.command], key: "n"))
    }

    @Test func omarchyKeymapInheritedDefaultsUseThePlatformTable() {
        let text = "map cmd+n toggle_flag"
        let chord = Chord(mods: [.command], key: "n")
        let linux = parseLinuxKeymap(text)
        #expect(linux.diagnostics.isEmpty)
        #expect(linux.keymap.builtinOverrides[.toggleFlag] == chord)
        #expect(linux.keymap.builtinOverrides[.newSession] == nil)
        #expect(BuiltinAction.newSession.linuxDefaultChord == Chord(mods: [.control, .shift], key: "t"))

        let mac = parseKeymap(text)
        #expect(mac.diagnostics == [KeymapDiagnostic(line: 1, message: "chord conflicts with built-in 'new_session'; map skipped")])
        #expect(mac.keymap.builtinOverrides[.toggleFlag] == nil)
        #expect(mac.keymap.equivalent(for: .newSession) == chord)
    }

    @Test(arguments: [
        "map cmd+n>ctrl+, toggle_flag",
        "map ctrl+, new_session\nmap ctrl+shift+t>g toggle_flag",
        "map cmd+n>ctrl+, toggle_flag\nmap ctrl+shift+g toggle_split",
    ])
    func omarchyKeymapRejectedAlternativesKeepDefaults(text: String) {
        let (keymap, diagnostics) = parseLinuxKeymap(text)

        #expect(BuiltinAction.toggleFlag.linuxDefaultChord == Chord(mods: [.control, .shift], key: "g"))
        #expect(keymap.builtinOverrides[.toggleFlag] == nil)
        #expect(!keymap.builtinUnbound.contains(.toggleFlag))
        #expect(keymap.builtinSequences[.toggleFlag]?.isEmpty != false)
        #expect(keymap.builtinOverrides[.toggleSplit] == nil)
        #expect(diagnostics.count == text.split(separator: "\n").count)
    }

    @Test(arguments: ["cmd+n>ctrl+,", "ctrl+,"])
    func omarchyKeymapKeepsValidSiblingOfReservedAlternative(reserved: String) throws {
        let (keymap, diagnostics) = parseLinuxKeymap("map \(reserved)|ctrl+space>g --repeat toggle_flag")
        let sequence = try #require(parseKeybind("ctrl+space>g"))

        #expect(keymap.builtinOverrides[.toggleFlag] == nil)
        #expect(keymap.builtinUnbound.contains(.toggleFlag))
        #expect(keymap.builtinSequences[.toggleFlag] == [sequence])
        #expect(keymap.builtinRepeating.contains(.toggleFlag))
        #expect(diagnostics.count == 1)
    }

    @Test func omarchyKeymapUninstallKeepsUserShortcutActive() throws {
        let fixture = try KeymapFixture()
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        let original = "map cmd+n toggle_flag\n"
        let chord = Chord(mods: [.command], key: "n")
        try FileManager.default.createDirectory(at: fixture.config, withIntermediateDirectories: false)
        try original.write(to: path, atomically: true, encoding: .utf8)

        try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
        let installed = loadLinuxKeymap(configDirectory: fixture.config)
        #expect(installed.diagnostics.isEmpty)
        #expect(installed.keymap.builtinOverrides[.toggleFlag] == chord)

        try #require(fixture.service.apply(fixture.plan(install: false)).succeeded)
        #expect(try String(contentsOf: path, encoding: .utf8) == original)
        let uninstalled = loadLinuxKeymap(configDirectory: fixture.config)
        #expect(uninstalled.diagnostics.isEmpty)
        #expect(uninstalled.keymap.builtinOverrides[.toggleFlag] == chord)
    }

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
            try IntegrationFilesystem.apply(operation, keymapCheckpoint: { step in
                guard step == .beforePublish else { return }
                try edit.write(to: path, atomically: true, encoding: .utf8)
            })
        }
        #expect(try String(contentsOf: path, encoding: .utf8) == edit)
    }

    @Test func omarchyKeymapBackupHasIndependentBytes() throws {
        let fixture = try KeymapFixture()
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        let original = Data("# original\r\n# no trailing newline".utf8)
        try FileManager.default.createDirectory(at: fixture.config, withIntermediateDirectories: false)
        try original.write(to: path)
        let editor = try FileHandle(forWritingTo: path)
        defer { try? editor.close() }

        let plan = try fixture.plan(install: true)
        let backup = URL(fileURLWithPath: try #require(plan.steps.first?.path))
        try #require(fixture.service.apply(plan).succeeded)
        try editor.truncate(atOffset: 0)
        try editor.write(contentsOf: Data("# editor save\n".utf8))

        #expect(try Data(contentsOf: backup) == original)
        #expect(try Data(contentsOf: path).suffix(original.count) == original)
    }

    @Test(arguments: [true, false])
    func omarchyKeymapChangedBackupBlocksPublication(replaceWithHardLink: Bool) throws {
        let fixture = try KeymapFixture()
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        let original = Data("# original keymap\n".utf8)
        let fm = FileManager.default
        try fm.createDirectory(at: fixture.config, withIntermediateDirectories: false)
        try original.write(to: path)

        let plan = try fixture.plan(install: true)
        let backup = URL(fileURLWithPath: try #require(plan.steps.first?.path))
        let operation = try #require(plan.operations.first)
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, keymapCheckpoint: { step in
                guard step == .beforePublish else { return }
                try fm.removeItem(at: backup)
                if replaceWithHardLink { try fm.linkItem(at: path, to: backup) }
            })
        }
        #expect(try Data(contentsOf: path) == original)
        try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
    }

    #if compiler(>=6.3)
    @Test(arguments: [true, false], KeymapWriteStep.allCases)
    func omarchyKeymapRewriteSurvivesProcessDeath(install: Bool, step: KeymapWriteStep) async throws {
        let fixture = try KeymapFixture()
        let config = fixture.config
        let path = ConfigPaths.keymapPath(configDirectory: config)
        let fm = FileManager.default
        try fm.createDirectory(at: config, withIntermediateDirectories: false)
        try Data("# user keymap\r\nmap ctrl+shift+e new_session".utf8).write(to: path)
        if !install { try #require(fixture.service.apply(fixture.plan(install: true)).succeeded) }
        let old = try Data(contentsOf: path)
        let plan = try fixture.plan(install: install)
        guard case .editKeymap(let edit) = try #require(plan.operations.first) else {
            Issue.record("Expected a keymap edit")
            return
        }
        let new = Data(try #require(edit.contents).utf8)
        let previousEntries = Set(try fm.contentsOfDirectory(atPath: config.path))
        try await killDuringKeymapEdit(config: config, install: install, step: step)

        try #require(fm.fileExists(atPath: path.path))
        let active = try Data(contentsOf: path)
        #expect(active == (step == .published ? new : old))
        let backups = try fm.contentsOfDirectory(atPath: config.path).filter {
            $0.hasSuffix(".bak") && !previousEntries.contains($0)
        }
        if step == .backupStaged {
            #expect(backups.isEmpty)
        } else {
            try #require(backups.count == 1)
            let backup = config.appendingPathComponent(try #require(backups.first))
            #expect(try Data(contentsOf: backup) == old)
        }
    }

    @Test(arguments: [KeymapWriteStep.beforePublish, .published])
    func omarchyKeymapPristineRemovalSurvivesProcessDeath(step: KeymapWriteStep) async throws {
        let fixture = try KeymapFixture()
        try #require(fixture.service.apply(fixture.plan(install: true)).succeeded)
        let path = ConfigPaths.keymapPath(configDirectory: fixture.config)
        let original = try Data(contentsOf: path)
        let plan = try fixture.plan(install: false)
        guard case .editKeymap(let edit) = try #require(plan.operations.first) else {
            Issue.record("Expected a keymap edit")
            return
        }
        try #require(edit.contents == nil)

        try await killDuringKeymapEdit(config: fixture.config, install: false, step: step)

        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(atPath: fixture.config.path)
        if step == .beforePublish {
            #expect(entries == [path.lastPathComponent])
            #expect(try Data(contentsOf: path) == original)
        } else {
            #expect(!fm.fileExists(atPath: path.path))
            try #require(entries.count == 1)
            let backup = fixture.config.appendingPathComponent(try #require(entries.first))
            #expect(backup.lastPathComponent.hasSuffix(".bak"))
            #expect(try Data(contentsOf: backup) == original)
        }
    }

    private func killDuringKeymapEdit(config: URL, install: Bool, step: KeymapWriteStep) async throws {
        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [config = config as URL, install = install as Bool, stepName = step.rawValue as String] in
            let service = KeymapFixture.makeService(root: config.deletingLastPathComponent())
            let plan = try service.planOmarchyKeymap(install: install, configDirectory: config)
            guard let operation = plan.operations.first else { return }
            _ = try IntegrationFilesystem.apply(operation, keymapCheckpoint: { checkpoint in
                if checkpoint.rawValue == stepName {
                    // Never let a pending signal advance to the next filesystem operation.
                    guard kill(getpid(), SIGKILL) == 0 else { _exit(1) }
                    while true { _ = pause() }
                }
            })
        }
    }
    #endif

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

    @Test(arguments: [true, false])
    func omarchyKeymapRetargetedDirectoryDuringApplyIsRefused(sharedTarget: Bool) throws {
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
        let original = Data("# identical keymaps\n".utf8)
        if sharedTarget {
            let target = fixture.root.appendingPathComponent("shared-keymap.conf")
            try original.write(to: target)
            for keymap in [firstKeymap, secondKeymap] {
                try fm.createSymbolicLink(at: keymap, withDestinationURL: target)
            }
        } else {
            for keymap in [firstKeymap, secondKeymap] { try original.write(to: keymap) }
        }
        let plan = try fixture.plan(install: true)
        let operation = try #require(plan.operations.first)

        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, keymapCheckpoint: { step in
                guard step == .backupPublished else { return }
                try fm.removeItem(at: fixture.config)
                try fm.createSymbolicLink(at: fixture.config, withDestinationURL: second)
            })
        }
        #expect(try Data(contentsOf: firstKeymap) == original)
        #expect(try Data(contentsOf: secondKeymap) == original)
    }
}

private final class KeymapFixture {
    let root: URL
    let config: URL
    let service: IntegrationService

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        config = root.appendingPathComponent("config", isDirectory: true)
        service = Self.makeService(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    static func makeService(root: URL) -> IntegrationService {
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return IntegrationService(environment: IntegrationEnvironment(
            homeDirectory: root,
            executableURL: root.appendingPathComponent("agtermctl-linux"),
            pathDirectories: [],
            resourceRoot: checkout.appendingPathComponent("packaging/linux")
        ))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func plan(install: Bool) throws -> IntegrationPlan {
        try service.planOmarchyKeymap(install: install, configDirectory: config)
    }
}
