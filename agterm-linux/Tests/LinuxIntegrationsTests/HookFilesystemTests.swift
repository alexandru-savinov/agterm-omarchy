import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
@testable import LinuxIntegrations

struct HookFilesystemTests {
    @Test(arguments: [false, true])
    func backupIsSyncedBeforeTheLiveNameChanges(remove: Bool) throws {
        let fixture = try Fixture()
        let path = fixture.root.appendingPathComponent("plugin.js")
        try fixture.write("old", to: path, mode: 0o640)
        let editor = try FileHandle(forWritingTo: path)
        defer { try? editor.close() }
        var steps: [HookFilesystemStep] = []
        _ = try IntegrationFilesystem.apply(Self.pluginOperation(path, remove: remove), hookCheckpoint: {
            steps.append($0)
        })

        let writeSteps: [HookFilesystemStep] = [.replacementStaged, .beforePublish]
        let removeSteps: [HookFilesystemStep] = [.beforeRemovalVerification, .removalVerified]
        let backupSteps: [HookFilesystemStep] = [.backupStaged, .backupPublished, .backupSynced]
        let publication: [HookFilesystemStep] = [.published, .publicationSynced]
        #expect(steps == backupSteps + (remove ? removeSteps : writeSteps) + publication + (remove ? [.discarded] : []))

        try editor.truncate(atOffset: 0)
        try editor.write(contentsOf: Data("editor save".utf8))
        let backup = IntegrationFilesystem.backupURL(forTarget: path.path)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "old")
        #expect(try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int == 0o640)
    }

    @Test func freshlyCreatedParentDirectoriesAreSyncedBeforePublishing() throws {
        let fixture = try Fixture()
        let path = fixture.root.appendingPathComponent("profile/extensions/plugin.js")
        var steps: [HookFilesystemStep] = []
        _ = try IntegrationFilesystem.apply(Self.pluginOperation(path, backup: false), hookCheckpoint: {
            steps.append($0)
        })
        #expect(steps == [.parentCreated, .parentSynced, .parentCreated, .parentSynced,
                          .replacementStaged, .beforePublish, .published, .publicationSynced])
    }

    @Test(arguments: [false, true], [false, true])
    func backupMustStillExistAtPublication(remove: Bool, alreadyPresent: Bool) throws {
        let fixture = try Fixture()
        let path = fixture.root.appendingPathComponent("plugin.js")
        try fixture.write("old", to: path)
        let backup = IntegrationFilesystem.backupURL(forTarget: path.path)
        if alreadyPresent { try fixture.write("first backup", to: backup) }
        let operation = Self.pluginOperation(path, remove: remove, backup: !alreadyPresent)
        let checkpoint: HookFilesystemStep = remove ? .beforeRemovalVerification : .beforePublish
        #expect(throws: IntegrationServiceError.self) {
            try IntegrationFilesystem.apply(operation, hookCheckpoint: {
                if $0 == checkpoint { try FileManager.default.removeItem(at: backup) }
            })
        }
        #expect((try? String(contentsOf: path, encoding: .utf8)) == "old")
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    #if compiler(>=6.3)
    @Test(arguments: [HookFilesystemStep.backupStaged, .backupPublished, .backupSynced,
                      .beforeRemovalVerification, .removalVerified, .published, .publicationSynced, .discarded])
    func intentionalPluginRemovalSurvivesProcessDeath(step: HookFilesystemStep) async throws {
        let fixture = try Fixture()
        let path = fixture.root.appendingPathComponent("plugin.js")
        try fixture.write("old", to: path)
        let inode = try #require(FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber)

        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [path = path as URL, name = step.rawValue as String] in
            _ = try IntegrationFilesystem.apply(Self.pluginOperation(path, remove: true), hookCheckpoint: {
                Self.killAt($0, name: name)
            })
        }

        let removed = [.published, .publicationSynced, .discarded].contains(step)
        if removed {
            #expect(!FileManager.default.fileExists(atPath: path.path))
        } else {
            #expect((try? String(contentsOf: path, encoding: .utf8)) == "old")
        }
        try Self.checkBackup(path, expected: step != .backupStaged)
        let trash = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
            .filter { $0.hasPrefix(".agterm-hooks-removed-") }
        if step == .published || step == .publicationSynced {
            try #require(trash.count == 1)
            let trashedPath = fixture.root.appendingPathComponent(try #require(trash.first))
            let trashedInode = try FileManager.default.attributesOfItem(atPath: trashedPath.path)[.systemFileNumber]
            #expect(trashedInode as? NSNumber == inode)
        } else {
            #expect(trash.isEmpty)
        }
    }

    @Test(arguments: [HookFilesystemStep.backupStaged, .backupPublished, .backupSynced,
                      .replacementStaged, .beforePublish, .published, .publicationSynced])
    func pluginReplacementSurvivesProcessDeath(step: HookFilesystemStep) async throws {
        let fixture = try Fixture()
        let path = fixture.root.appendingPathComponent("plugin.js")
        try fixture.write("old", to: path)

        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [path = path as URL, name = step.rawValue as String] in
            _ = try IntegrationFilesystem.apply(Self.pluginOperation(path), hookCheckpoint: {
                Self.killAt($0, name: name)
            })
        }

        let replaced = [.published, .publicationSynced].contains(step)
        #expect((try? String(contentsOf: path, encoding: .utf8)) == (replaced ? "new" : "old"))
        try Self.checkBackup(path, expected: step != .backupStaged)
    }

    @Test(arguments: [(HookFilesystemStep.parentCreated, 1), (.parentSynced, 1),
                      (.parentCreated, 2), (.parentSynced, 2),
                      (.replacementStaged, 1), (.beforePublish, 1), (.published, 1), (.publicationSynced, 1)])
    func firstPluginInstallCanBeRetriedAfterProcessDeath(interruption: (HookFilesystemStep, Int)) async throws {
        let (step, occurrence) = interruption
        let fixture = try Fixture()
        let profile = fixture.root.appendingPathComponent("profile")
        let extensions = profile.appendingPathComponent("extensions")
        let path = extensions.appendingPathComponent("plugin.js")

        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [path = path as URL, name = step.rawValue as String, occurrence = occurrence as Int] in
            var remaining = occurrence
            _ = try IntegrationFilesystem.apply(Self.pluginOperation(path, backup: false), hookCheckpoint: {
                guard $0.rawValue == name else { return }
                remaining -= 1
                if remaining == 0 { Self.killAt($0, name: name) }
            })
        }

        let stoppedAtProfile = [.parentCreated, .parentSynced].contains(step) && occurrence == 1
        #expect(FileManager.default.fileExists(atPath: profile.path))
        #expect(FileManager.default.fileExists(atPath: extensions.path) == !stoppedAtProfile)
        let published = [.published, .publicationSynced].contains(step)
        #expect(FileManager.default.fileExists(atPath: path.path) == published)
        if !published { _ = try IntegrationFilesystem.apply(Self.pluginOperation(path, backup: false)) }
        #expect(try String(contentsOf: path, encoding: .utf8) == "new")
        try Self.checkBackup(path, expected: false)
    }

    @Test(arguments: [HookFilesystemStep.replacementStaged, .beforePublish,
                      .published, .publicationSynced, .discarded])
    func sharedAssetsStayLiveThroughAnAliasedPluginDirectory(step: HookFilesystemStep) async throws {
        let fixture = try Fixture()
        let source = fixture.root.appendingPathComponent("bundled")
        let assets = fixture.root.appendingPathComponent("agent-status").resolvingSymlinksInPath()
        let relative = "pi/agterm-status.ts"
        try fixture.write("old", to: assets.appendingPathComponent(relative))
        try fixture.write("new", to: source.appendingPathComponent(relative))
        let alias = fixture.root.appendingPathComponent("extensions")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: assets.appendingPathComponent("pi"))

        let root = fixture.root
        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [root = root as URL, name = step.rawValue as String] in
            let source = root.appendingPathComponent("bundled")
            let assets = root.appendingPathComponent("agent-status").resolvingSymlinksInPath()
            let expected = IntegrationFilesystem.fingerprint(assets)
            let operation = IntegrationOperation.replaceDirectory(
                source: source.path, destination: assets.path, displayPath: assets.path,
                expectedSource: IntegrationFilesystem.fingerprint(source), expectedDestination: expected,
                expectedDisplayPath: expected, bakedCLI: nil
            )
            _ = try IntegrationFilesystem.apply(operation, hookCheckpoint: { Self.killAt($0, name: name) })
        }

        let published = [.published, .publicationSynced, .discarded].contains(step)
        let plugin = alias.appendingPathComponent("agterm-status.ts")
        #expect((try? String(contentsOf: plugin, encoding: .utf8)) == (published ? "new" : "old"))
    }

    private static func killAt(_ step: HookFilesystemStep, name: String) {
        guard step.rawValue == name else { return }
        guard kill(getpid(), SIGKILL) == 0 else { _exit(1) }
        while true { _ = pause() }
    }

    private static func checkBackup(_ path: URL, expected: Bool) throws {
        let backup = IntegrationFilesystem.backupURL(forTarget: path.path)
        if expected {
            #expect(try String(contentsOf: backup, encoding: .utf8) == "old")
        } else {
            #expect(!FileManager.default.fileExists(atPath: backup.path))
        }
    }
    #endif

    private static func pluginOperation(_ path: URL, remove: Bool = false, backup: Bool = true) -> IntegrationOperation {
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        let expected = IntegrationFilesystem.fingerprint(target)
        let expectedBackup = backup ? FileFingerprint(value: "missing") : nil
        if remove {
            return .removeFile(path: path.path, target: target.path, expected: expected, expectedBackup: expectedBackup)
        }
        return .writeText(path: path.path, target: target.path, contents: "new", backup: backup,
                          expectedPath: IntegrationFilesystem.fingerprint(path), expectedTarget: expected,
                          expectedBackup: expectedBackup, protectedWrite: true)
    }
}
