import Foundation
import agtermCore

public extension IntegrationService {
    func planOmarchyKeymap(install: Bool, configDirectory: URL? = nil) throws -> IntegrationPlan {
        let path = ConfigPaths.keymapPath(configDirectory: configDirectory ?? keymapConfigDirectory())
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        let type = IntegrationFilesystem.itemType(path)
        guard type == nil || type == .typeRegular else {
            return keymapConflict("Expected a regular keymap file at \(path.path).")
        }

        let expectedPath = IntegrationFilesystem.fingerprint(path)
        let expectedTarget = IntegrationFilesystem.fingerprint(target)
        let existing: String?
        if type == .typeRegular {
            let bytes = try Data(contentsOf: target)
            let text = String(decoding: bytes, as: UTF8.self)
            guard bytes.elementsEqual(text.utf8) else {
                return keymapConflict("The keymap at \(path.path) is not valid UTF-8.")
            }
            existing = text
        } else {
            existing = nil
        }

        let userText = existing ?? ""
        let managed = OmarchyKeymapBlock.find(in: userText)
        let contents: String
        let action: String
        switch (install, managed) {
        case (_, .edited):
            return keymapConflict("The managed Omarchy block at \(path.path) was edited or is incomplete.")
        case (true, .installed), (false, .absent):
            return IntegrationPlan(kind: .keymap, steps: [], operations: [])
        case (true, .absent):
            let profile = try readOmarchyKeymap()
            let block = OmarchyKeymapBlock.make(profile: profile, newFile: existing == nil)
            contents = block + userText
            let lineOffset = block.utf8.filter { $0 == 10 }.count
            let allowed = parseKeymap(userText).diagnostics.map {
                KeymapDiagnostic(line: $0.line == 0 ? 0 : $0.line + lineOffset, message: $0.message)
            }
            if let diagnostic = parseKeymap(contents).diagnostics.first(where: { !allowed.contains($0) }) {
                return keymapConflict("\(path.path): \(diagnostic.message)")
            }
            action = existing == nil ? "Create" : "Add profile to"
        case (false, .installed(let range, let newFile)):
            var remaining = userText
            remaining.removeSubrange(range)
            if remaining.isEmpty, newFile {
                let step = IntegrationPlanStep(action: "Remove", path: path.path, detail: "Remove the profile-only keymap.")
                return IntegrationPlan(kind: .keymap, steps: [step],
                                       operations: [.removeFile(path: path.path, expected: expectedPath)])
            }
            contents = remaining
            action = "Remove profile from"
        }

        let backup = existing.map { _ in "\(target.path).omarchy-\(UUID().uuidString).bak" }
        var steps: [IntegrationPlanStep] = []
        if let backup {
            steps.append(IntegrationPlanStep(action: "Backup", path: backup, detail: "Save the current keymap."))
        }
        steps.append(IntegrationPlanStep(action: action, path: path.path, detail: "Apply the change on keymap reload."))
        let operation = IntegrationOperation.writeText(
            path: path.path, target: target.path, contents: contents, backup: backup != nil,
            expectedPath: expectedPath, expectedTarget: expectedTarget,
            expectedBackup: backup.map { _ in FileFingerprint(value: "missing") }, backupPath: backup
        )
        return IntegrationPlan(kind: .keymap, steps: steps, operations: [operation])
    }

    private func readOmarchyKeymap() throws -> String {
        guard let resource = environment.resource(named: "keymaps")?.appendingPathComponent("omarchy.conf"),
              IntegrationFilesystem.itemType(resource) == .typeRegular else {
            throw IntegrationServiceError.invalidResource("The bundled Omarchy keymap is missing.")
        }
        let profile = try String(contentsOf: resource, encoding: .utf8)
        let parsed = parseKeymap(profile)
        guard parsed.diagnostics.isEmpty, !parsed.keymap.commands.isEmpty, profile.hasSuffix("\n") else {
            throw IntegrationServiceError.invalidResource("The bundled Omarchy keymap is invalid.")
        }
        return profile
    }

    private func keymapConfigDirectory() -> URL {
        let liveDirectory = PersistenceStore.defaultDirectory
        let stateDir = DebugStateDirectory.configStateDirectory(environment: environment.probeEnvironment,
                                                                liveDirectory: liveDirectory)
        let state = environment.probeEnvironment[DebugStateDirectory.environmentKey].flatMap {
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
        "\(begin)\(newFile ? "new" : "existing") \(digest(profile)) >>>\n\(profile)\(end)"
    }

    static func find(in text: String) -> Self {
        guard text.contains(begin) || text.contains(end.dropLast()) else { return .absent }
        guard let start = text.range(of: begin), let finish = text.range(of: end),
              start.lowerBound == text.startIndex || text[text.index(before: start.lowerBound)].isNewline,
              let headerEnd = text[start.upperBound...].firstIndex(of: "\n"),
              headerEnd < finish.lowerBound else { return .edited }
        let body = String(text[text.index(after: headerEnd)..<finish.lowerBound])
        let header = text[start.upperBound..<headerEnd]
        let newFile = header == "new \(digest(body)) >>>"
        guard newFile || header == "existing \(digest(body)) >>>" else { return .edited }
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
