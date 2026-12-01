import Foundation
import agtermCore

public extension IntegrationService {
    func planOmarchyKeymap(install: Bool, configDirectory: URL? = nil) throws -> IntegrationPlan {
        try planOmarchyKeymap(install: install, configDirectory: configDirectory,
                              liveDirectory: PersistenceStore.defaultDirectory)
    }
}

extension IntegrationService {
    func planOmarchyKeymap(install: Bool, configDirectory: URL? = nil, liveDirectory: URL) throws -> IntegrationPlan {
        let path = ConfigPaths.keymapPath(configDirectory: configDirectory ?? keymapConfigDirectory(liveDirectory))
        let directory = path.deletingLastPathComponent()
        let directoryTarget = IntegrationFilesystem.resolvedDirectoryTarget(directory)
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        let type = IntegrationFilesystem.itemType(path)
        let targetType = IntegrationFilesystem.itemType(target)
        let isLink = type == .typeSymbolicLink
        guard (type == nil && targetType == nil)
            || ((isLink || type == .typeRegular) && targetType == .typeRegular) else {
            return keymapConflict("Expected a regular keymap file at \(path.path).")
        }

        let expectedPath = IntegrationFilesystem.fingerprint(path)
        let expectedTarget: FileFingerprint
        let existing: String?
        if targetType == .typeRegular {
            let bytes = try Data(contentsOf: target)
            let text = String(decoding: bytes, as: UTF8.self)
            guard bytes.elementsEqual(text.utf8) else {
                return keymapConflict("The keymap at \(path.path) is not valid UTF-8.")
            }
            expectedTarget = IntegrationFilesystem.fingerprint(target, contents: bytes)
            existing = text
        } else {
            expectedTarget = .missing
            existing = nil
        }
        guard IntegrationFilesystem.resolvedDirectoryTarget(directory).path == directoryTarget.path,
              IntegrationFilesystem.resolvedWriteTarget(path).path == target.path,
              isLink || expectedPath == expectedTarget,
              IntegrationFilesystem.fingerprint(target) == expectedTarget else {
            throw IntegrationServiceError.stalePlan(path.path)
        }

        let userText = existing ?? ""
        let managed = OmarchyKeymapBlock.find(in: userText)
        let contents: String?
        let action: String
        switch (install, managed) {
        case (_, .edited):
            return keymapConflict("The managed Omarchy block at \(path.path) was edited or is incomplete.")
        case (true, .installed), (false, .absent):
            return IntegrationPlan(kind: .keymap, steps: [], operations: [])
        case (true, .absent):
            let profile = try readOmarchyKeymap()
            let block = OmarchyKeymapBlock.make(profile: profile, newFile: existing == nil)
            let merged = block + userText
            contents = merged
            let lineOffset = block.utf8.filter { $0 == 10 }.count
            var allowed = parseLinuxKeymap(userText).diagnostics.map {
                KeymapDiagnostic(line: $0.line == 0 ? 0 : $0.line + lineOffset, message: $0.message)
            }
            for diagnostic in parseLinuxKeymap(merged).diagnostics {
                guard let index = allowed.firstIndex(of: diagnostic) else {
                    return keymapConflict("\(path.path): \(diagnostic.message)")
                }
                allowed.remove(at: index)
            }
            action = existing == nil ? "Create" : "Add profile to"
        case (false, .installed(let range, let newFile)):
            var remaining = userText
            remaining.removeSubrange(range)
            contents = remaining.isEmpty && newFile && !isLink ? nil : remaining
            action = contents == nil ? "Remove" : "Remove profile from"
        }

        let backup = URL(fileURLWithPath: "\(target.path).omarchy-\(UUID().uuidString).bak")
        var steps: [IntegrationPlanStep] = []
        if existing != nil {
            steps.append(IntegrationPlanStep(action: "Backup", path: backup.path, detail: "Save the current keymap."))
        }
        steps.append(IntegrationPlanStep(action: action, path: path.path, detail: "Apply the change on keymap reload."))
        let operation = IntegrationOperation.editKeymap(KeymapFileEdit(
            path: path, target: target, directoryTarget: directoryTarget,
            expectedPath: expectedPath, expectedTarget: expectedTarget,
            backup: backup, contents: contents
        ))
        return IntegrationPlan(kind: .keymap, steps: steps, operations: [operation])
    }

    private func readOmarchyKeymap() throws -> String {
        guard let resource = environment.resource(named: "keymaps")?.appendingPathComponent("omarchy.conf"),
              IntegrationFilesystem.itemType(resource) == .typeRegular else {
            throw IntegrationServiceError.invalidResource("The bundled Omarchy keymap is missing.")
        }
        let profile = try String(contentsOf: resource, encoding: .utf8)
        let parsed = parseLinuxKeymap(profile)
        guard parsed.diagnostics.isEmpty, !parsed.keymap.commands.isEmpty, profile.hasSuffix("\n") else {
            throw IntegrationServiceError.invalidResource("The bundled Omarchy keymap is invalid.")
        }
        return profile
    }

    private func keymapConfigDirectory(_ liveDirectory: URL) -> URL {
        var variables = environment.probeEnvironment
        #if DEBUG
        if let adopted = DebugStateDirectory.adopted(environment: variables, liveDirectory: liveDirectory) {
            variables[DebugStateDirectory.environmentKey] = adopted
        }
        #endif
        let stateDir = DebugStateDirectory.configStateDirectory(environment: variables, liveDirectory: liveDirectory)
        let state = variables[DebugStateDirectory.environmentKey].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        } ?? liveDirectory
        // SettingsStore.load() can quarantine a malformed file. The offline preview is a pure read.
        let setting = (try? Data(contentsOf: state.appendingPathComponent("settings.json")))
            .flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }?.configDirectory
        return ConfigPaths.configDirectory(setting: setting, stateDir: stateDir, home: environment.homeDirectory)
    }

    private func keymapConflict(_ detail: String) -> IntegrationPlan {
        IntegrationPlan(kind: .keymap, steps: [], conflicts: [detail], operations: [])
    }
}

private enum OmarchyKeymapBlock {
    case absent
    case edited
    case installed(Range<String.Index>, newFile: Bool)

    private static let begin = "# >>> agterm keymap profile omarchy "
    private static let end = "# <<< agterm keymap profile omarchy <<<\n"

    static func make(profile: String, newFile: Bool) -> String {
        let origin = newFile ? "new" : "existing"
        return "\(begin)\(origin) \(digest("\(origin)\n\(profile)")) >>>\n\(profile)\(end)"
    }

    static func find(in text: String) -> Self {
        guard text.contains(begin) || text.contains(end.dropLast()) else { return .absent }
        guard let start = text.range(of: begin), let finish = text.range(of: end),
              start.lowerBound == text.startIndex || text[text.index(before: start.lowerBound)].isNewline,
              let headerEnd = text[start.upperBound...].firstIndex(of: "\n"),
              headerEnd < finish.lowerBound else { return .edited }
        let body = String(text[text.index(after: headerEnd)..<finish.lowerBound])
        let header = text[start.upperBound..<headerEnd]
        let newFile = header == "new \(digest("new\n\(body)")) >>>"
        // A round-one checksum can establish that the body is intact. It cannot authorize deletion.
        let legacyHash = digest(body)
        let legacy = header == "new \(legacyHash) >>>" || header == "existing \(legacyHash) >>>"
        guard newFile || header == "existing \(digest("existing\n\(body)")) >>>" || legacy else { return .edited }
        let remainder = text[finish.upperBound...]
        guard !remainder.contains(begin), !remainder.contains(end.dropLast()) else { return .edited }
        return .installed(start.lowerBound..<finish.upperBound, newFile: newFile)
    }

    private static func digest(_ text: String) -> String {
        var value = StableDigest()
        value.add(text)
        return value.hex
    }
}
