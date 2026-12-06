import Foundation
import agtermCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

public extension IntegrationService {
    func planAgentHooks(only: IntegrationHookAgent? = nil, install: Bool = true,
                        probeOpenCodeVersion: Bool = true) throws -> IntegrationPlan {
        guard geteuid() != 0 else {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   conflicts: ["Run agent hook setup as the desktop user."], operations: [])
        }
        let agents = only.map { [$0] } ?? IntegrationHookAgent.allCases
        let preferences = try install && skipOpenCode && agents.contains(.opencode)
            ? [planOpenCodePreference(skip: true)] : []
        var plans = try preferences + agents.map { agent in
            if agent == .opencode, install, skipsOpenCodeInstallation {
                return IntegrationPlan(kind: .hooks, steps: [],
                                       warnings: [openCodeOptedOut ? Self.openCodeOptOutDetail : "Skipping the OpenCode plugin."],
                                       operations: [])
            }
            let detection = agent == .opencode
                ? resolveOpenCodeActivation(probeVersion: install && probeOpenCodeVersion) : nil
            let plan = try planAgent(agent, install: install, openCode: detection)
            if !install, !plan.canApply, plan.conflicts.isEmpty, !agentIsInstalled(agent, openCode: detection) {
                return IntegrationPlan(kind: .hooks, steps: [],
                                       warnings: ["\(agent.rawValue): skipped: not installed"], operations: [])
            }
            return plan
        }
        if install, only == nil { plans.append(try planAdditionalAgentHooks()) }
        var seenSteps: Set<IntegrationPlanStep> = []
        var seenConflicts: Set<String> = []
        return IntegrationPlan(kind: .hooks, steps: plans.flatMap(\.steps).filter { seenSteps.insert($0).inserted },
                               warnings: plans.flatMap(\.warnings),
                               conflicts: plans.flatMap(\.conflicts).filter { seenConflicts.insert($0).inserted },
                               operations: deduplicatingHookAssets(plans.flatMap(\.operations)))
    }
}

extension IntegrationService {
    func activationStatus(_ agent: IntegrationHookAgent) -> IntegrationItemStatus {
        let path: String?
        switch agent {
        case .claude: path = environment.claudeSettingsFile.path
        case .codex: path = environment.codexSettingsFile.path
        case .pi: path = environment.piExtensionFile.path
        case .opencode: return activationOpenCodePluginStatus()
        }
        guard environment.hasAgentExecutable(agent) else {
            return IntegrationItemStatus(kind: agent.kind, state: .notInstalled, path: path,
                                         detail: "Agent executable was not detected.", agentInstalled: false)
        }
        do {
            let plan = try planAgent(agent, install: true, openCode: nil)
            if !plan.conflicts.isEmpty {
                return IntegrationItemStatus(kind: agent.kind, state: .conflict, path: path,
                                             detail: plan.conflicts.joined(separator: " "), agentInstalled: true)
            }
            let missing = plan.canApply || !plan.warnings.isEmpty
            return IntegrationItemStatus(kind: agent.kind, state: missing ? .notInstalled : .installed,
                                         path: path, detail: plan.warnings.joined(separator: " "), agentInstalled: true)
        } catch {
            return IntegrationItemStatus(kind: agent.kind, state: .unavailable, path: path,
                                         detail: error.localizedDescription, agentInstalled: true)
        }
    }

    func checkHookFile(path: URL, target: URL) throws {
        let ancestor = IntegrationFilesystem.validationAnchor(for: path.deletingLastPathComponent())
        let resolvedAncestor = ancestor.resolvingSymlinksInPath()
        guard !IntegrationFilesystem.isDanglingSymbolicLink(path),
              IntegrationFilesystem.itemType(resolvedAncestor) == .typeDirectory,
              IntegrationFilesystem.itemType(target).map({ $0 == .typeRegular }) ?? true else {
            throw IntegrationServiceError.conflicts(["\(path.path) does not resolve to a regular hook file."])
        }
    }

    func appendProtectedHookWrite(expected: HookWriteTarget, contents: (existing: String?, updated: String),
                                  steps: inout [IntegrationPlanStep], operations: inout [IntegrationOperation],
                                  validations: [IntegrationOperation], install: Bool = true) throws {
        let backup = try hookBackup(path: expected.target, exists: contents.existing != nil, steps: &steps)
        operations.append(contentsOf: validations)
        operations.append(.writeText(
            path: expected.path.path, target: expected.target.path, contents: contents.updated, backup: backup != nil,
            expectedPath: expected.pathFingerprint,
            expectedTarget: expected.targetFingerprint,
            expectedBackup: backup, protectedWrite: true
        ))
        let action = install ? (contents.existing == nil ? "Create" : "Update") : "Remove hooks"
        steps.append(IntegrationPlanStep(action: action, path: expected.path.path, detail: "Write agterm lifecycle configuration."))
    }

    func hookBackup(path: URL, exists: Bool, steps: inout [IntegrationPlanStep],
                    detail: String = "Save the existing hook configuration.") throws -> FileFingerprint? {
        guard exists else { return nil }
        let backup = IntegrationFilesystem.backupURL(forTarget: path.path)
        let directory = try ProtectedIntegrationDirectory(backup.deletingLastPathComponent())
        guard try !directory.hasUsableBackup(backup.lastPathComponent) else { return nil }
        steps.append(IntegrationPlanStep(action: "Backup", path: backup.path, detail: detail))
        return FileFingerprint(value: "missing")
    }
}

private extension IntegrationService {
    func agentIsInstalled(_ agent: IntegrationHookAgent, openCode: OpenCodeDetection?) -> Bool {
        agent == .opencode ? openCode?.executableFound == true : environment.hasAgentExecutable(agent)
    }

    func planAgent(_ agent: IntegrationHookAgent, install: Bool, openCode: OpenCodeDetection?) throws -> IntegrationPlan {
        if install, let failure = openCode?.activationProbeFailure,
           openCode?.version == nil, openCode?.activationConflict == nil {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   warnings: ["opencode: skipped: \(failure) \(Self.openCodeSkipHint)"], operations: [])
        }
        if install, !agentIsInstalled(agent, openCode: openCode) {
            let hint = agent == .opencode ? ". \(Self.openCodeSkipHint)" : ""
            return IntegrationPlan(kind: .hooks, steps: [],
                                   warnings: ["\(agent.rawValue): skipped: not installed\(hint)"], operations: [])
        }
        if agent == .claude { return planClaudeHooks(install: install, createProfile: true) }

        var steps: [IntegrationPlanStep] = []
        var warnings: [String] = []
        var conflicts: [String] = []
        var operations: [IntegrationOperation] = []
        if agent == .codex {
            appendCodexPlan(steps: &steps, warnings: &warnings, conflicts: &conflicts,
                            operations: &operations, activationInstall: install)
        } else if !install {
            appendPluginRemoval(agent, steps: &steps, conflicts: &conflicts, operations: &operations)
        }
        if install, conflicts.isEmpty {
            guard let source = environment.resource(named: "agent-status") else {
                throw IntegrationServiceError.invalidResource("The bundled agent-status scripts are unavailable.")
            }
            switch agent {
            case .pi:
                try appendPiPlan(source: source, steps: &steps, warnings: &warnings,
                                 conflicts: &conflicts, operations: &operations, agentActivation: true)
            case .opencode:
                try appendOpenCodePlan(source: source, steps: &steps, warnings: &warnings,
                                       conflicts: &conflicts, operations: &operations, activationDetection: openCode)
            case .claude, .codex: break
            }
            if conflicts.isEmpty, operations.contains(where: \.changesFilesystem) || warnings.isEmpty {
                return try planWithHookAssets(source: source, steps: steps, warnings: warnings, operations: operations)
            }
        }
        return IntegrationPlan(kind: .hooks, steps: steps, warnings: warnings, conflicts: conflicts, operations: operations)
    }

    func planAdditionalAgentHooks() throws -> IntegrationPlan {
        var steps: [IntegrationPlanStep] = []
        var warnings: [String] = []
        var conflicts: [String] = []
        var operations: [IntegrationOperation] = []
        let copilot = appendCopilotPlan(steps: &steps, warnings: &warnings, conflicts: &conflicts, operations: &operations)
        let agy = appendAgyPlan(steps: &steps, conflicts: &conflicts, operations: &operations)
        guard copilot || agy else {
            return IntegrationPlan(kind: .hooks, steps: steps, warnings: warnings, conflicts: conflicts, operations: [])
        }
        guard let source = environment.resource(named: "agent-status") else {
            throw IntegrationServiceError.invalidResource("The bundled agent-status scripts are unavailable.")
        }
        let plan = try planWithHookAssets(source: source, steps: steps, warnings: warnings, operations: operations)
        return IntegrationPlan(kind: .hooks, steps: plan.steps, warnings: warnings,
                               conflicts: conflicts + plan.conflicts, operations: plan.operations)
    }

    func planWithHookAssets(source: URL, steps: [IntegrationPlanStep], warnings: [String],
                            operations: [IntegrationOperation]) throws -> IntegrationPlan {
        guard let cli = hooksCommandLineTool() else {
            throw IntegrationServiceError.invalidResource(
                "A persistent agtermctl installation is required before lifecycle hooks can be installed.")
        }
        var assetSteps: [IntegrationPlanStep] = []
        var assetConflicts: [String] = []
        var assets: [IntegrationOperation] = []
        guard appendHookAssets(source: source, hooksCLI: cli, steps: &assetSteps, conflicts: &assetConflicts,
                               operations: &assets) else {
            return IntegrationPlan(kind: .hooks, steps: [], conflicts: assetConflicts, operations: [])
        }
        if !assets.isEmpty || !operations.isEmpty {
            assets.insert(contentsOf: [source, cli].map {
                .validate(path: $0.path, expected: IntegrationFilesystem.fingerprint($0))
            }, at: 0)
        }
        return IntegrationPlan(kind: .hooks, steps: assetSteps + steps, warnings: warnings,
                               operations: assets + operations)
    }

    func deduplicatingHookAssets(_ operations: [IntegrationOperation]) -> [IntegrationOperation] {
        var seenAssets: Set<String> = []
        return operations.filter { operation in
            switch operation {
            case .replaceDirectory(_, let path, _, _, _, _, _, _), .validate(let path, _):
                return seenAssets.insert(path).inserted
            default: return true
            }
        }
    }

    func appendPluginRemoval(_ agent: IntegrationHookAgent, steps: inout [IntegrationPlanStep], conflicts: inout [String],
                             operations: inout [IntegrationOperation]) {
        if agent == .pi {
            appendPluginRemoval(at: (environment.piExtensionFile.path, AgentHooksInstall.piExtensionMarker,
                                     AgentHooksInstall.piExtensionRelativePath),
                                steps: &steps, conflicts: &conflicts, operations: &operations)
            return
        }
        var seen: Set<String> = []
        for (path, version) in openCodeActivationPluginPaths() {
            guard seen.insert(IntegrationFilesystem.resolvedWriteTarget(path).path).inserted else { continue }
            appendPluginRemoval(at: (path.path, AgentHooksInstall.OpenCode.marker(version: version),
                                     AgentHooksInstall.OpenCode.relativePath(version: version)),
                                steps: &steps, conflicts: &conflicts, operations: &operations)
        }
    }

    func appendPluginRemoval(at plugin: (path: String, marker: String, resource: String), steps: inout [IntegrationPlanStep],
                             conflicts: inout [String], operations: inout [IntegrationOperation]) {
        let (path, marker, resource) = plugin
        let url = URL(fileURLWithPath: path)
        guard IntegrationFilesystem.itemType(url) == .typeRegular else { return }
        let target = IntegrationFilesystem.resolvedWriteTarget(url)
        do {
            let expected = IntegrationFilesystem.fingerprint(target)
            guard let existing = try IntegrationFilesystem.read(target), existing.firstHookLine == marker else { return }
            let bundled = environment.resource(named: "agent-status").flatMap {
                try? String(contentsOf: $0.appendingPathComponent(resource), encoding: .utf8)
            }
            guard LifecyclePlugin.isOwned(existing, marker: marker, bundled: bundled) else {
                conflicts.append("\(path) contains customized or unrecognized plugin code and will not be removed.")
                return
            }
            let backup = try hookBackup(path: target, exists: true, steps: &steps)
            operations.append(.removeFile(path: path, target: target.path, expected: expected, expectedBackup: backup))
            steps.append(IntegrationPlanStep(action: "Remove", path: path, detail: "Remove the managed lifecycle plugin."))
        } catch let error as IntegrationServiceError {
            conflicts.append(error.description)
        } catch {
            conflicts.append("\(path) could not be read and will not be changed.")
        }
    }
}

struct HookWriteTarget {
    let path: URL
    let target: URL
    let pathFingerprint: FileFingerprint
    let targetFingerprint: FileFingerprint

    init(path: URL, target: URL) {
        self.path = path
        self.target = target
        pathFingerprint = IntegrationFilesystem.fingerprint(path)
        targetFingerprint = IntegrationFilesystem.fingerprint(target)
    }
}

extension String {
    var firstHookLine: Substring {
        split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline).first ?? ""
    }
}
