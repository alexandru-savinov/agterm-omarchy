import Foundation
import agtermCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension IntegrationService {
    func launcherOwnershipContents(launcher: URL, target: URL) -> String {
        "agterm-cli-launcher-v1\n\(launcher.standardizedFileURL.path)\n\(target.standardizedFileURL.path)\n"
    }

    func launcherOwnershipMatches(launcher: URL, target: URL) -> Bool {
        guard let contents = try? String(contentsOf: environment.launcherOwnershipFile, encoding: .utf8)
        else { return false }
        return contents == launcherOwnershipContents(launcher: launcher, target: target)
    }

    /// The durable CLI path written into installed lifecycle wrappers.
    /// Native and extracted builds can use their bundled sibling. AppImage/Flatpak executable paths are
    /// ephemeral or sandbox-local, so those builds may install hooks only when a separate persistent CLI
    /// is already available on PATH, in a known package location, or through an existing owned launcher.
    func hooksCommandLineTool() -> URL? {
        if environment.portableLauncherAllowed, let bundled = environment.bundledCLI() { return bundled }
        if let cli = environment.pathCLI() {
            if let bundled = environment.bundledCLI(),
               cli.resolvingSymlinksInPath() == bundled.resolvingSymlinksInPath() {
                return nil
            }
            return cli
        }
        if let cli = environment.packageCLI() { return cli }
        let launcher = environment.userBinDirectory.appendingPathComponent("agtermctl")
        guard FileManager.default.isExecutableFile(atPath: launcher.path), ownedLauncher(launcher) else {
            return nil
        }
        return launcher
    }
}

public extension IntegrationService {
    func planCommandLineTool() throws -> IntegrationPlan {
        let status = cliStatus()
        let launcher = environment.userBinDirectory.appendingPathComponent("agtermctl")
        if status.state == .installed, status.path != launcher.path {
            return emptyPlan(.commandLineTool)
        }
        guard environment.portableLauncherAllowed else {
            throw IntegrationServiceError.invalidResource(
                "Sandboxed AppImage and Flatpak builds cannot own a persistent host ~/.local/bin launcher."
            )
        }
        guard let tool = environment.bundledCLI() else {
            throw IntegrationServiceError.invalidResource("The bundled agtermctl executable is unavailable.")
        }
        // scripts/install-linux.sh installs the real CLI at this exact path. Replacing that executable
        // with a symlink to itself would destroy it, so an in-place personal install is already complete.
        if tool.standardizedFileURL == launcher.standardizedFileURL {
            return emptyPlan(.commandLineTool)
        }
        if status.state == .installed, launcherOwnershipMatches(launcher: launcher, target: tool) {
            return emptyPlan(.commandLineTool)
        }
        if status.state == .conflict {
            return IntegrationPlan(kind: .commandLineTool, steps: [],
                                   conflicts: ["\(launcher.path) is not an agterm-owned launcher."], operations: [])
        }
        let ownership = environment.launcherOwnershipFile
        let ownershipFingerprint = IntegrationFilesystem.fingerprint(ownership)
        let managedOwnership = ownershipFingerprint.value.hasPrefix("file:")
            && ((try? String(contentsOf: ownership, encoding: .utf8))?
                .hasPrefix("agterm-cli-launcher-v1\n") == true)
        if ownershipFingerprint.value != "missing", !managedOwnership {
            return IntegrationPlan(
                kind: .commandLineTool, steps: [],
                conflicts: ["\(ownership.path) is not an agterm-owned launcher record."], operations: [])
        }
        let link = IntegrationOperation.symlink(
            path: launcher.path,
            target: tool.path,
            expectedPath: IntegrationFilesystem.fingerprint(launcher),
            expectedTarget: IntegrationFilesystem.fingerprint(tool)
        )
        let record = IntegrationOperation.writeText(
            path: ownership.path,
            target: ownership.path,
            contents: launcherOwnershipContents(launcher: launcher, target: tool),
            backup: false,
            expectedPath: ownershipFingerprint,
            expectedTarget: ownershipFingerprint,
            expectedBackup: nil
        )
        return IntegrationPlan(kind: .commandLineTool,
                               steps: [
                                   IntegrationPlanStep(action: "Record", path: ownership.path,
                                                       detail: "Record ownership for safe future repairs."),
                                   IntegrationPlanStep(action: "Link", path: launcher.path,
                                                       detail: "Point to \(tool.path)"),
                               ],
                               warnings: ["Ensure ~/.local/bin is present on PATH."],
                               operations: [record, link])
    }

    func planHooks() throws -> IntegrationPlan {
        let preference = try skipOpenCode ? planOpenCodePreference(skip: true) : nil
        guard let source = environment.resource(named: "agent-status") else {
            throw IntegrationServiceError.invalidResource("The bundled agent-status scripts are unavailable.")
        }
        guard let hooksCLI = hooksCommandLineTool() else {
            throw IntegrationServiceError.invalidResource(
                "A persistent agtermctl installation is required before lifecycle hooks can be installed."
            )
        }
        var steps = preference?.steps ?? []
        var warnings: [String] = []
        var conflicts = preference?.conflicts ?? []
        var operations = preference?.operations ?? []
        guard appendHookAssets(source: source, hooksCLI: hooksCLI, steps: &steps, conflicts: &conflicts,
                               operations: &operations) else {
            return IntegrationPlan(kind: .hooks, steps: steps, warnings: warnings,
                                   conflicts: conflicts, operations: operations)
        }

        appendClaudePlan(steps: &steps, conflicts: &conflicts, operations: &operations) { existing, _ in
            try AgentHooksInstall.mergeClaudeSettings(
                existing: existing, scriptDir: environment.hooksDirectory.path,
                recognizeGuardedLauncher: true
            )
        }
        appendShellPlans(steps: &steps, conflicts: &conflicts, operations: &operations)
        appendCodexPlan(steps: &steps, warnings: &warnings, conflicts: &conflicts, operations: &operations)
        appendCopilotPlan(steps: &steps, warnings: &warnings, conflicts: &conflicts, operations: &operations)
        appendAgyPlan(steps: &steps, conflicts: &conflicts, operations: &operations)
        try appendPiPlan(source: source, steps: &steps, warnings: &warnings,
                         conflicts: &conflicts, operations: &operations)
        try appendOpenCodePlan(source: source, steps: &steps, warnings: &warnings,
                               conflicts: &conflicts, operations: &operations)

        if operations.contains(where: \.changesFilesystem) {
            // The preview established both assets as dependencies even when the installed hooks directory
            // was already current. Reject the whole transaction if either changes before confirmation.
            operations.insert(.validate(path: hooksCLI.path,
                                        expected: IntegrationFilesystem.fingerprint(hooksCLI)), at: 0)
            operations.insert(.validate(path: source.path,
                                        expected: IntegrationFilesystem.fingerprint(source)), at: 0)
        }

        return IntegrationPlan(kind: .hooks, steps: steps, warnings: warnings,
                               conflicts: conflicts, operations: operations)
    }

    func planClaudeHooks(install: Bool = true, createProfile: Bool = false) -> IntegrationPlan {
        guard geteuid() != 0 else {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   conflicts: ["Run Claude Code hook setup as the desktop user."], operations: [])
        }
        let launcher = environment.claudeHooksExecutable
        if install, !environment.hasExecutableClaudeLauncher(launcher) {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   conflicts: ["Claude Code hook launcher is missing or not executable at \(launcher)."],
                                   operations: [])
        }
        let profile = environment.claudeSettingsFile.deletingLastPathComponent()
        if install, !createProfile, !FileManager.default.fileExists(atPath: profile.path),
           !IntegrationFilesystem.isDanglingSymbolicLink(profile) {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   warnings: ["Claude Code's profile is missing at \(profile.path). Re-run after it exists."],
                                   operations: [])
        }
        var steps: [IntegrationPlanStep] = []
        var conflicts: [String] = []
        var operations: [IntegrationOperation] = []
        appendClaudePlan(steps: &steps, conflicts: &conflicts, operations: &operations,
                         install: install) { existing, backup in
            try AgentHooksInstall.configureClaudeSettings(
                existing: existing, scriptDir: environment.hooksDirectory.path,
                guardedExecutable: launcher, install: install, originalBackup: backup
            )
        }
        return IntegrationPlan(kind: .hooks, steps: steps, conflicts: conflicts, operations: operations)
    }

    func planSkill() throws -> IntegrationPlan {
        guard let source = environment.resource(named: "agent-skill") else {
            throw IntegrationServiceError.invalidResource("The bundled agent skill is unavailable.")
        }
        let fm = FileManager.default
        let home = environment.homeDirectory.path
        let targets = SkillInstall.installTargets(
            home: home,
            claudeExists: fm.fileExists(atPath: home + "/.claude"),
            codexExists: fm.fileExists(atPath: home + "/.codex")
        )
        var steps: [IntegrationPlanStep] = []
        var conflicts: [String] = []
        var operations: [IntegrationOperation] = []
        var currentTargetValidations: [IntegrationOperation] = []
        var plannedDestinations: Set<String> = []
        for target in targets {
            let displayDestination = URL(fileURLWithPath: target.skillDirectory, isDirectory: true)
            let destination = IntegrationFilesystem.resolvedDirectoryTarget(displayDestination)
            if IntegrationFilesystem.isDanglingSymbolicLink(displayDestination) {
                conflicts.append(
                    "\(target.agent): \(displayDestination.path) is a dangling user-owned symlink."
                )
                continue
            }
            let exists = fm.fileExists(atPath: destination.path)
            let skill = try? String(contentsOf: destination.appendingPathComponent("SKILL.md"), encoding: .utf8)
            guard SkillInstall.mayOverwrite(directoryExists: exists, existingSKILL: skill) else {
                conflicts.append("\(target.agent): \(displayDestination.path) contains an unrelated skill.")
                continue
            }
            if exists, IntegrationFilesystem.directoryMatches(source: source, destination: destination,
                                                              bakedCLI: nil) {
                currentTargetValidations.append(.validate(
                    path: displayDestination.path,
                    expected: IntegrationFilesystem.fingerprint(displayDestination)
                ))
                if displayDestination.standardizedFileURL != destination.standardizedFileURL {
                    currentTargetValidations.append(.validate(
                        path: destination.path,
                        expected: IntegrationFilesystem.fingerprint(destination)
                    ))
                }
                continue
            }
            guard plannedDestinations.insert(destination.standardizedFileURL.path).inserted else {
                let validationPath = IntegrationFilesystem.validationAnchor(for: displayDestination)
                // An existing alias anchor can include the directory this plan replaces.
                // Validate its preview before any writes, as for already-current targets.
                currentTargetValidations.append(.validate(
                    path: validationPath.path,
                    expected: IntegrationFilesystem.fingerprint(validationPath)
                ))
                steps.append(IntegrationPlanStep(
                    action: "Share", path: displayDestination.path,
                    detail: "Uses the same resolved managed skill directory as another detected agent."
                ))
                continue
            }
            operations.append(.replaceDirectory(
                source: source.path,
                destination: destination.path,
                displayPath: displayDestination.path,
                expectedSource: IntegrationFilesystem.fingerprint(source),
                expectedDestination: IntegrationFilesystem.fingerprint(destination),
                expectedDisplayPath: IntegrationFilesystem.fingerprint(displayDestination),
                bakedCLI: nil
            ))
            var detail = "Install the bundled skill for \(target.agent) from \(source.path)."
            if displayDestination.path != destination.path {
                detail += " Preserve the symlink and update its target at \(destination.path)."
            }
            steps.append(IntegrationPlanStep(action: exists ? "Update" : "Install",
                                             path: displayDestination.path, detail: detail))
        }
        if operations.contains(where: \.changesFilesystem) {
            operations.insert(contentsOf: currentTargetValidations, at: 0)
        }
        return IntegrationPlan(kind: .skill, steps: steps, conflicts: conflicts, operations: operations)
    }
}

extension IntegrationOperation {
    var changesFilesystem: Bool {
        if case .validate = self { return false }
        return true
    }
}

extension IntegrationService {
    func emptyPlan(_ kind: IntegrationPlanKind) -> IntegrationPlan {
        IntegrationPlan(kind: kind, steps: [], operations: [])
    }

    private var agentHookPaths: [HookAssetPath] {
        let home = environment.homeDirectory
        var paths = [".zshrc", ".bashrc", ".config/fish/config.fish", ".claude.json"].map {
            HookAssetPath(url: home.appendingPathComponent($0))
        }
        let codexProfiles = [environment.defaultCodexProfile, environment.codexSettingsFile.deletingLastPathComponent()]
        let claudeProfiles = [environment.defaultClaudeProfile, environment.claudeSettingsFile.deletingLastPathComponent()]
        let piProfiles = [environment.defaultPiAgentDirectory, environment.piAgentDirectory]
        let openCodeProfiles = [home.appendingPathComponent(".config/opencode"), globalOpenCodeDirectory,
                                openCodeActivationDirectory].compactMap { $0 }
        let profiles = [
            (codexProfiles, ["config.toml", "hooks.json"]),
            (claudeProfiles, ["settings.json", "settings.local.json"]),
            (piProfiles, ["settings.json", "models.json", "keybindings.json"]),
            (openCodeProfiles, ["config.json", "opencode.json", "opencode.jsonc", "tui.json", "tui.jsonc"]),
        ]
        for (directories, files) in profiles {
            for directory in Set(directories.map(\.path)).sorted() {
                let url = URL(fileURLWithPath: directory, isDirectory: true)
                paths.append(HookAssetPath(url: url))
                paths.append(contentsOf: files.map { HookAssetPath(url: url.appendingPathComponent($0)) })
            }
        }
        for directory in Set(piProfiles.map(\.path)).sorted() {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("extensions/agterm-status.ts")
            paths.append(HookAssetPath(url: url, pluginRelativePath: AgentHooksInstall.piExtensionRelativePath))
        }
        for directory in Set(openCodeProfiles.map(\.path)).sorted() {
            for version in AgentHooksInstall.OpenCode.Version.allCases {
                let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: directory, version: version)
                paths.append(HookAssetPath(url: URL(fileURLWithPath: path),
                                           pluginRelativePath: AgentHooksInstall.OpenCode.relativePath(version: version)))
            }
        }
        for key in ["OPENCODE_CONFIG", "OPENCODE_TUI_CONFIG"] {
            if let file = environment.probeEnvironment[key], !file.isEmpty {
                paths.append(HookAssetPath(url: URL(fileURLWithPath: file)))
            }
        }
        return paths
    }

    func hookAssetPaths(hooksCLI: URL) -> [HookAssetPath] {
        agentHookPaths + [HookAssetPath(url: hooksCLI)]
    }

    func appendHookAssets(source: URL, hooksCLI: URL, steps: inout [IntegrationPlanStep],
                          conflicts: inout [String], operations: inout [IntegrationOperation]) -> Bool {
        let displayDestination = environment.hooksDirectory
        let destination = IntegrationFilesystem.resolvedDirectoryTarget(displayDestination)
        let bakedCLI = hooksCLI.path
        if IntegrationFilesystem.isDanglingSymbolicLink(displayDestination) {
            conflicts.append("\(displayDestination.path) is a dangling symlink.")
            return false
        }
        let paths = hookAssetPaths(hooksCLI: hooksCLI)
        if let conflict = IntegrationFilesystem.hookAssetAliasConflict(destination: destination.path, paths: paths)
            ?? IntegrationFilesystem.hookAssetContentConflict(source: source, destination: destination) {
            conflicts.append(conflict)
            return false
        }
        if IntegrationFilesystem.directoryMatches(source: source, destination: destination, bakedCLI: bakedCLI) { return true }

        let exists = FileManager.default.fileExists(atPath: destination.path)
        operations.append(.replaceDirectory(
            source: source.path,
            destination: destination.path,
            displayPath: displayDestination.path,
            expectedSource: IntegrationFilesystem.fingerprint(source),
            expectedDestination: IntegrationFilesystem.fingerprint(destination),
            expectedDisplayPath: IntegrationFilesystem.fingerprint(displayDestination),
            bakedCLI: bakedCLI,
            hookPaths: paths
        ))
        var detail = "Copy the bundled lifecycle scripts from \(source.path)."
        if displayDestination.path != destination.path {
            detail += " Preserve the symlink and update its target at \(destination.path)."
        }
        steps.append(IntegrationPlanStep(action: exists ? "Replace" : "Install", path: displayDestination.path, detail: detail))
        steps.append(IntegrationPlanStep(action: "Configure", path: displayDestination.path,
                                         detail: "Use the durable agtermctl at \(bakedCLI)."))
        return true
    }

    func appendClaudePlan(steps: inout [IntegrationPlanStep], conflicts: inout [String],
                          operations: inout [IntegrationOperation], install: Bool = true,
                          transform: (String?, String?) throws -> (json: String, changed: Bool)) {
        let path = environment.claudeSettingsFile
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        do {
            if IntegrationFilesystem.isDanglingSymbolicLink(path) ||
                IntegrationFilesystem.isDanglingSymbolicLink(path.deletingLastPathComponent()) {
                conflicts.append("\(path.path) is a dangling symbolic link and will not be changed.")
                return
            }
            if let type = IntegrationFilesystem.itemType(target), type != .typeRegular {
                conflicts.append("\(path.path) does not resolve to a regular settings file.")
                return
            }
            let expectedPath = IntegrationFilesystem.fingerprint(path)
            let expectedTarget = IntegrationFilesystem.fingerprint(target)
            let existing = try IntegrationFilesystem.read(target)
            let backup = IntegrationFilesystem.backupURL(forTarget: target.path)
            let backupType = IntegrationFilesystem.itemType(backup)
            let original = !install && backupType == .typeRegular ? try? IntegrationFilesystem.read(backup) : nil
            let merged = try transform(existing, original)
            guard merged.changed else { return }
            let expectedBackup = try hookBackup(path: target, exists: existing != nil, steps: &steps,
                                                detail: "Save the existing Claude Code settings.")
            operations.append(.writeText(
                path: path.path, target: target.path, contents: merged.json, backup: expectedBackup != nil,
                expectedPath: expectedPath, expectedTarget: expectedTarget,
                expectedBackup: expectedBackup, protectedWrite: true
            ))
            let action = install ? (existing == nil ? "Create" : "Merge") : "Remove hooks"
            let detail = install ? "Configure Claude Code lifecycle hooks safely." : "Remove agterm-owned Claude Code hooks."
            steps.append(IntegrationPlanStep(action: action, path: path.path, detail: detail))
        } catch AgentHooksInstall.MergeError.malformedExistingSettings {
            conflicts.append("\(path.path) is invalid JSON and will not be changed.")
        } catch let error as IntegrationServiceError {
            conflicts.append(error.description)
        } catch {
            conflicts.append("\(path.path) could not be read and will not be changed.")
        }
    }

    func appendShellPlans(steps: inout [IntegrationPlanStep], conflicts: inout [String],
                          operations: inout [IntegrationOperation]) {
        let fm = FileManager.default
        typealias ShellEntry = (path: URL, existing: String?)
        typealias ShellGroup = (target: URL, contents: String, entries: [ShellEntry])
        var groups: [String: ShellGroup] = [:]
        var groupOrder: [String] = []
        var incompatibleTargets: Set<String> = []
        for relative in [".zshrc", ".bashrc", ".config/fish/config.fish"] {
            let path = environment.homeDirectory.appendingPathComponent(relative)
            if relative.hasSuffix("config.fish"),
               !fm.fileExists(atPath: path.deletingLastPathComponent().path) { continue }
            do {
                let existing = try IntegrationFilesystem.read(path)
                let script = relative.hasSuffix("config.fish")
                    ? AgentHooksInstall.fishIntegrationRelativePath : AgentHooksInstall.integrationRelativePath
                let state = IntegrationManagedMarkers.shellRCState(
                    existing: existing ?? "", scriptDir: environment.hooksDirectory.path,
                    scriptName: script
                )
                if state == .malformed {
                    conflicts.append("\(path.path) contains an incomplete agterm-managed block.")
                    continue
                }
                let merged = AgentHooksInstall.appendShellRC(existing: existing ?? "",
                                                             scriptDir: environment.hooksDirectory.path,
                                                             scriptName: script)
                guard merged.changed else { continue }
                let target = IntegrationFilesystem.resolvedWriteTarget(path)
                let targetKey = target.standardizedFileURL.path
                if var group = groups[targetKey] {
                    if group.contents == merged.contents {
                        group.entries.append((path, existing))
                        groups[targetKey] = group
                    } else {
                        incompatibleTargets.insert(targetKey)
                        conflicts.append(
                            "\(path.path) resolves to \(target.path), which also serves a shell requiring different syntax."
                        )
                    }
                    continue
                }
                groups[targetKey] = (target, merged.contents, [(path, existing)])
                groupOrder.append(targetKey)
            } catch {
                conflicts.append("\(path.path) could not be read and will not be changed.")
            }
        }

        for key in groupOrder where !incompatibleTargets.contains(key) {
            guard let group = groups[key], let primary = group.entries.first else { continue }
            operations.append(.writeText(
                path: primary.path.path, target: group.target.path, contents: group.contents, backup: false,
                expectedPath: IntegrationFilesystem.fingerprint(primary.path),
                expectedTarget: IntegrationFilesystem.fingerprint(group.target),
                expectedBackup: nil
            ))
            steps.append(IntegrationPlanStep(
                action: primary.existing == nil ? "Create" : "Append", path: primary.path.path,
                detail: "Load agterm shell integration in new terminals."
            ))
            for alias in group.entries.dropFirst() {
                operations.append(.validate(
                    path: alias.path.path, expected: IntegrationFilesystem.fingerprint(alias.path)
                ))
                steps.append(IntegrationPlanStep(
                    action: "Share", path: alias.path.path,
                    detail: "Uses the same resolved shell startup file as another detected shell."
                ))
            }
        }
    }

    func appendCodexPlan(steps: inout [IntegrationPlanStep], warnings: inout [String],
                         conflicts: inout [String], operations: inout [IntegrationOperation],
                         activationInstall: Bool? = nil) {
        let path = environment.codexSettingsFile
        if activationInstall == nil, !FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path) {
            warnings.append("No Codex profile was detected; Codex hooks will be skipped.")
            return
        }
        do {
            let target = IntegrationFilesystem.resolvedWriteTarget(path)
            if activationInstall != nil { try checkHookFile(path: path, target: target) }
            let expected = HookWriteTarget(path: path, target: target)
            let existing = try IntegrationFilesystem.read(target)
            let scriptDir = environment.hooksDirectory.path
            let external = path.deletingLastPathComponent().appendingPathComponent("hooks.json")
            var externalChecks: [IntegrationOperation] = []
            if activationInstall == true {
                if AgentHooksInstall.codexHooksAreDisabled(in: existing ?? "") {
                    warnings.append("Codex hooks are disabled in \(path.path) by [features] hooks or its codex_hooks alias.")
                    return
                }
                let target = IntegrationFilesystem.resolvedWriteTarget(external)
                externalChecks = (target.path == external.path ? [external] : [external, target]).map {
                    .validate(path: $0.path, expected: IntegrationFilesystem.fingerprint($0))
                }
                if IntegrationFilesystem.itemType(target) == .typeRegular,
                   AgentHooksInstall.codexHooksConflict(withJSON: try Data(contentsOf: target), scriptDir: scriptDir) {
                    conflicts.append("\(external.path) already registers an agterm hook command. Review the duplicate before installing inline hooks.")
                    return
                }
            }
            let outcome = activationInstall.map {
                AgentHooksInstall.configureCodexConfig(existing: existing ?? "", scriptDir: scriptDir, install: $0)
            } ?? AgentHooksInstall.mergeCodexConfig(existing: existing ?? "", scriptDir: scriptDir)
            switch outcome {
            case .merged(let contents):
                if let install = activationInstall {
                    try appendProtectedHookWrite(expected: expected, contents: (existing, contents),
                                                 steps: &steps, operations: &operations,
                                                 validations: externalChecks, install: install)
                } else {
                    let backup = existing?.isEmpty == false
                    operations.append(.writeText(
                        path: path.path, target: target.path, contents: contents, backup: backup,
                        expectedPath: expected.pathFingerprint, expectedTarget: expected.targetFingerprint,
                        expectedBackup: backup ? backupFingerprint(for: target) : nil
                    ))
                    if backup {
                        steps.append(IntegrationPlanStep(action: "Backup",
                                                         path: AgentHooksInstall.backupPath(for: target.path),
                                                         detail: "Save the existing Codex configuration."))
                    }
                    steps.append(IntegrationPlanStep(action: existing == nil ? "Create" : "Merge", path: path.path,
                                                     detail: "Configure Codex lifecycle hooks safely."))
                }
                if activationInstall != false {
                    warnings.append("Review new or updated Codex hooks with /hooks before trusting them.")
                }
            case .unchanged:
                if activationInstall == nil, !IntegrationManagedMarkers.codexBlockIsCurrent(
                    existing: existing ?? "", scriptDir: scriptDir
                ) {
                    conflicts.append("\(path.path) contains an unrecognized agterm marker block.")
                }
            case .hooksExist:
                conflicts.append("\(path.path) contains incompatible custom Codex hooks or a modified agterm block.")
            case .unparseable:
                conflicts.append("\(path.path) is invalid TOML and will not be changed.")
            }
        } catch let error as IntegrationServiceError {
            conflicts.append(error.description)
        } catch {
            conflicts.append("\(path.path) could not be read or is not a regular hook file.")
        }
    }

    // Only an existing Copilot root is touched; the hooks file is agterm's alone, so it gets no backup. A cookbook
    // recipe file would post every status twice; the planner cannot remove files, so it is reported for removal.
    func appendCopilotPlan(steps: inout [IntegrationPlanStep], warnings: inout [String],
                           conflicts: inout [String], operations: inout [IntegrationOperation]) {
        let base = environment.copilotDirectory
        guard FileManager.default.fileExists(atPath: base.path) else { return }
        let hooks = base.appendingPathComponent("hooks", isDirectory: true)
        let path = hooks.appendingPathComponent(AgentHooksInstall.Copilot.fileName)
        do {
            let existing = try IntegrationFilesystem.read(path)
            switch AgentHooksInstall.Copilot.mergeHooks(existing: existing, scriptDir: environment.hooksDirectory.path) {
            case .merged(let contents):
                let target = IntegrationFilesystem.resolvedWriteTarget(path)
                operations.append(.writeText(
                    path: path.path, target: target.path, contents: contents, backup: false,
                    expectedPath: IntegrationFilesystem.fingerprint(path),
                    expectedTarget: IntegrationFilesystem.fingerprint(target), expectedBackup: nil
                ))
                steps.append(IntegrationPlanStep(action: existing == nil ? "Create" : "Update", path: path.path,
                                                 detail: "Configure GitHub Copilot CLI lifecycle hooks."))
            case .unchanged:
                break
            case .userOwned:
                conflicts.append("\(path.path) runs commands that are not agterm's and will not be changed.")
            case .unparseable:
                conflicts.append("\(path.path) is invalid JSON and will not be changed.")
            }
        } catch {
            conflicts.append("\(path.path) could not be read and will not be changed.")
        }
        let cookbook = hooks.appendingPathComponent(AgentHooksInstall.Copilot.cookbookFileName)
        if let text = try? IntegrationFilesystem.read(cookbook), AgentHooksInstall.Copilot.callsAgtermWrapper(text) {
            warnings.append("Remove \(cookbook.path): it posts every Copilot CLI status a second time.")
        }
    }

    // Only an existing agy config directory is touched, and the named hook merges beside the user's own.
    func appendAgyPlan(steps: inout [IntegrationPlanStep], conflicts: inout [String],
                       operations: inout [IntegrationOperation]) {
        let base = URL(fileURLWithPath: AgentHooksInstall.Agy.configDirectory(home: environment.homeDirectory.path), isDirectory: true)
        guard FileManager.default.fileExists(atPath: base.path) else { return }
        let path = base.appendingPathComponent("hooks.json")
        do {
            let existing = try IntegrationFilesystem.read(path)
            switch AgentHooksInstall.Agy.mergeHooks(existing: existing, scriptDir: environment.hooksDirectory.path) {
            case .merged(let contents):
                let backup = existing?.isEmpty == false
                let target = IntegrationFilesystem.resolvedWriteTarget(path)
                operations.append(.writeText(
                    path: path.path, target: target.path, contents: contents, backup: backup,
                    expectedPath: IntegrationFilesystem.fingerprint(path),
                    expectedTarget: IntegrationFilesystem.fingerprint(target),
                    expectedBackup: backup ? backupFingerprint(for: target) : nil
                ))
                if backup {
                    steps.append(IntegrationPlanStep(action: "Backup", path: AgentHooksInstall.backupPath(for: target.path),
                                                     detail: "Save the existing Antigravity CLI hooks."))
                }
                steps.append(IntegrationPlanStep(action: backup ? "Merge" : "Create", path: path.path,
                                                 detail: "Configure Antigravity CLI lifecycle hooks."))
            case .unchanged:
                break
            case .userOwned:
                conflicts.append("\(path.path) has its own \"agterm-status\" hook and will not be changed.")
            case .unparseable:
                conflicts.append("\(path.path) is invalid JSON and will not be changed.")
            }
        } catch {
            conflicts.append("\(path.path) could not be read and will not be changed.")
        }
    }

    func appendPiPlan(source package: URL, steps: inout [IntegrationPlanStep],
                      warnings: inout [String], conflicts: inout [String],
                      operations: inout [IntegrationOperation], agentActivation: Bool = false) throws {
        let base = environment.piAgentDirectory
        var isDirectory: ObjCBool = false
        let profileExists = FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory)
        if !agentActivation, !profileExists {
            warnings.append("No Pi agent directory was detected at \(base.path); the Pi extension will be skipped.")
            return
        }
        if profileExists, !isDirectory.boolValue {
            conflicts.append("\(base.path) exists but is not a directory.")
            return
        }
        let source = package.appendingPathComponent(AgentHooksInstall.piExtensionRelativePath)
        guard let bundled = try? String(contentsOf: source, encoding: .utf8),
              bundled.contains(AgentHooksInstall.piExtensionMarker) else {
            throw IntegrationServiceError.invalidResource(
                "The bundled Pi extension is missing or invalid: \(source.path)"
            )
        }
        let plugin = PluginInstall(source: source, contents: bundled, path: environment.piExtensionFile,
                                   agentActivation: agentActivation)
        if appendPluginPlan(plugin, steps: &steps, conflicts: &conflicts, operations: &operations) {
            warnings.append("Restart Pi or run /reload after installing or updating its extension.")
        }
    }

    func appendOpenCodePlan(
        source package: URL, steps: inout [IntegrationPlanStep],
        warnings: inout [String], conflicts: inout [String],
        operations: inout [IntegrationOperation], activationDetection: OpenCodeDetection? = nil
    ) throws {
        if skipsOpenCodeInstallation { return }
        let detection = activationDetection ?? resolveOpenCode()
        if let conflict = detection.activationConflict {
            conflicts.append(conflict)
            return
        }
        guard let base = detection.configurationDirectory else {
            warnings.append("OpenCode configuration directory is unavailable; its plugin will be skipped.")
            return
        }
        var isDirectory: ObjCBool = false
        let profileExists = FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory)
        if activationDetection == nil, !profileExists {
            warnings.append(
                "No OpenCode configuration directory was detected at \(base.path); its plugin will be skipped.")
            return
        }
        if profileExists, !isDirectory.boolValue {
            conflicts.append("\(base.path) exists but is not a directory.")
            return
        }
        guard let version = detection.version else {
            if let unsupported = detection.unsupportedMajor {
                warnings.append("OpenCode major version \(unsupported) is unsupported. \(Self.openCodeSkipHint)")
            } else if detection.versionProbeDeferred {
                warnings.append("OpenCode version detection is deferred during dry-run; supply --opencode-version to preview a plugin plan.")
            } else {
                warnings.append("OpenCode major version is unknown; choose --opencode-version v1 or v2. \(Self.openCodeSkipHint)")
            }
            return
        }
        if detection.versionProbeDeferred {
            warnings.append("OpenCode plugin preview uses \(version.rawValue); installation verifies the executable's version.")
        }
        let source = package.appendingPathComponent(AgentHooksInstall.OpenCode.relativePath(version: version))
        guard let bundled = try? String(contentsOf: source, encoding: .utf8),
              bundled.contains(AgentHooksInstall.OpenCode.marker(version: version)) else {
            throw IntegrationServiceError.invalidResource(
                "The bundled OpenCode plugin is missing or invalid: \(source.path)"
            )
        }
        let path = URL(fileURLWithPath: AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: base.path, version: version))
        let plugin = PluginInstall(source: source, contents: bundled, path: path, agentActivation: activationDetection != nil)
        let firstPluginOperation = operations.endIndex
        if appendPluginPlan(plugin, steps: &steps, conflicts: &conflicts, operations: &operations) {
            operations.insert(.validate(path: openCodePreferencePath.path, expected: .missing), at: firstPluginOperation)
            warnings.append("Restart OpenCode after installing or updating its lifecycle plugin.")
        }
    }

    private func appendPluginPlan(_ plugin: PluginInstall, steps: inout [IntegrationPlanStep],
                                  conflicts: inout [String], operations: inout [IntegrationOperation]) -> Bool {
        let path = plugin.path
        do {
            let target = try hookPluginTarget(at: path)
            if plugin.agentActivation, IntegrationFilesystem.itemType(path) == .typeSymbolicLink {
                conflicts.append("\(path.path) is a user-owned symbolic link.")
                return false
            }
            let expected = HookWriteTarget(path: path, target: target)
            let existing = try IntegrationFilesystem.read(target)
            if let existing, !LifecyclePlugin.isOwned(existing, bundled: plugin.contents) {
                conflicts.append("\(path.path) contains user-owned, customized, or unrecognized plugin code and will not be changed.")
                return false
            }
            if let existing, LifecyclePlugin.isCurrent(existing, bundled: plugin.contents) { return false }
            let validation = IntegrationOperation.validate(path: plugin.source.path,
                                                           expected: IntegrationFilesystem.fingerprint(plugin.source))
            try appendProtectedHookWrite(expected: expected, contents: (existing, LifecyclePlugin.seal(plugin.contents)),
                                         steps: &steps, operations: &operations, validations: [validation])
            return true
        } catch let error as IntegrationServiceError {
            conflicts.append(error.description)
            return false
        } catch {
            conflicts.append("\(path.path) could not be read or is not a regular hook file.")
            return false
        }
    }

    func hookPluginTarget(at path: URL) throws -> URL {
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        try checkHookFile(path: path, target: target)
        return target
    }

    func backupFingerprint(for target: URL) -> FileFingerprint {
        IntegrationFilesystem.fingerprint(
            URL(fileURLWithPath: AgentHooksInstall.backupPath(for: target.path)))
    }
}

private struct PluginInstall {
    let source: URL
    let contents: String
    let path: URL
    let agentActivation: Bool
}
