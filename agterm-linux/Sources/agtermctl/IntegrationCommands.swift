import ArgumentParser
import Foundation
import LinuxIntegrations
import agtermCore

struct Integration: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Inspect or install local agterm integrations (no running app required).",
        subcommands: [Status.self, Install.self, Uninstall.self, Omarchy.self]
    )

    struct Omarchy: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage agterm’s terminal tag and default terminal selection on Omarchy."
        )

        enum Action: String, ExpressibleByArgument {
            case enable, status, disable
        }

        @Argument(help: "Enable, inspect, or remove the per-user Omarchy terminal integration.")
        var action: Action

        @Flag(name: .long, help: "Print the configuration status as JSON.")
        var json = false

        func run() throws {
            let integration = OmarchyTerminalIntegration()
            let result: OmarchyTerminalIntegration.Status
            switch action {
            case .enable: result = try integration.setEnabled(true)
            case .status: result = try integration.status()
            case .disable: result = try integration.setEnabled(false)
            }
            if json {
                try printJSON(result)
            } else {
                print("Omarchy terminal tag: \(result.state.rawValue)")
                print("Hyprland config: \(result.configPath)")
                print("Rule module: \(result.modulePath)")
                if let detail = result.detail { print(detail) }
                let selection = result.terminalSelection
                print("Default terminal list: \(selection.path)")
                print("Default terminal selection: \(selection.state.rawValue)")
                if let first = selection.firstEntry { print("First entry: \(first)") }
                if let detail = selection.detail { print(detail) }
                for warning in result.warnings {
                    if action == .enable { writeError("Warning: \(warning)") } else { print("Warning: \(warning)") }
                }
            }
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show CLI, hooks, and skill status.")

        @Flag(name: .long, help: "Print a stable JSON status object.")
        var json = false

        @Option(name: .long, help: "Ignored compatibility option; integrations do not use the control socket.")
        var socket: String?

        func run() throws {
            let snapshot = IntegrationService().status()
            if json {
                try printJSON(snapshot)
                return
            }
            for item in snapshot.items {
                let path = item.path.map { " (\($0))" } ?? ""
                print("\(item.kind.title): \(item.state.label)\(path)")
                print("  \(item.detail)")
            }
        }
    }

    struct Install: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install or update hooks, the bundled agent skill, or an Omarchy keymap profile."
        )

        @Argument(help: "Integration to install: hooks, skill, or keymap.")
        var integration: String

        @OptionGroup var keymap: KeymapProfileOptions

        @Option(name: .long, help: "Choose the OpenCode plugin major when detection is unavailable: v1, v2, or skip.")
        var opencodeVersion: String?

        @Flag(name: .long, help: "Print the exact plan without changing files.")
        var dryRun = false

        @Flag(name: .long, help: "Print the plan or result as JSON.")
        var json = false

        @Option(name: .long, help: "Ignored compatibility option; integrations do not use the control socket.")
        var socket: String?

        func validate() throws {
            if let opencodeVersion, !["v1", "v2", "skip"].contains(opencodeVersion) {
                throw ValidationError("opencode-version must be v1, v2, or skip")
            }
            guard ["hooks", "skill", "keymap"].contains(integration) else {
                throw ValidationError("integration must be hooks, skill, or keymap")
            }
            if integration == "keymap" {
                try keymap.requireOmarchy()
                if opencodeVersion != nil { throw ValidationError("--opencode-version applies to hooks") }
            } else if keymap.profile != nil || keymap.configDir != nil {
                throw ValidationError("--profile and --config-dir apply to keymap")
            }
        }

        func run() throws {
            let service = IntegrationService(openCodeVersion: opencodeVersion.flatMap(AgentHooksInstall.OpenCode.Version.init(rawValue:)),
                                             skipOpenCode: opencodeVersion == "skip")
            let plan: IntegrationPlan
            switch integration {
            case "hooks": plan = try service.planHooks()
            case "skill": plan = try service.planSkill()
            default: plan = try service.planOmarchyKeymap(install: true, configDirectory: keymap.directory)
            }
            try applyIntegrationPlan(plan, with: service, dryRun: dryRun, json: json)
        }
    }

    struct Uninstall: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the managed Omarchy keymap profile.")

        @Argument(help: "Integration to uninstall: keymap.") var integration: String
        @OptionGroup var keymap: KeymapProfileOptions
        @Flag(help: "Print the exact plan without changing files.") var dryRun = false
        @Flag(help: "Print the plan or result as JSON.") var json = false
        @Option(name: .long, help: "Ignored compatibility option; integrations do not use the control socket.")
        var socket: String?

        func validate() throws {
            guard integration == "keymap" else { throw ValidationError("integration must be keymap") }
            try keymap.requireOmarchy()
        }

        func run() throws {
            let service = IntegrationService()
            let plan = try service.planOmarchyKeymap(install: false, configDirectory: keymap.directory)
            try applyIntegrationPlan(plan, with: service, dryRun: dryRun, json: json)
        }
    }
}

struct KeymapProfileOptions: ParsableArguments {
    @Option(help: "Keymap profile to manage: omarchy.") var profile: String?
    @Option(help: "Override the agterm configuration directory containing keymap.conf.") var configDir: String?

    var directory: URL? { configDir.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    func requireOmarchy() throws {
        guard profile == "omarchy" else { throw ValidationError("keymap requires --profile omarchy") }
        if configDir == "" { throw ValidationError("--config-dir must not be empty") }
    }
}

private func applyIntegrationPlan(_ plan: IntegrationPlan, with service: IntegrationService,
                                  dryRun: Bool, json: Bool) throws {
    if dryRun {
        if json { try printJSON(PlanPreview(plan)) } else { print(plan.summary) }
        if !plan.conflicts.isEmpty { throw ExitCode(rawValue: 2) }
        return
    }
    if !plan.canApply {
        if !plan.conflicts.isEmpty {
            if json { try printJSON(PlanPreview(plan)) } else { writeError(plan.summary) }
            throw ExitCode(rawValue: 2)
        }
        if json { try printJSON(PlanPreview(plan)) } else { print("No changes are needed.") }
        return
    }
    let result = try service.apply(plan)
    if json {
        try printJSON(result)
    } else {
        for operation in result.results {
            print("\(operation.success ? "OK" : "FAILED") \(operation.action): \(operation.path)")
            print("  \(operation.message)")
        }
        for conflict in result.conflicts { print("SKIPPED conflict: \(conflict)") }
    }
    if !result.results.allSatisfy(\.success) { throw ExitCode(rawValue: 4) }
    if !result.conflicts.isEmpty { throw ExitCode(rawValue: 2) }
}

private struct PlanPreview: Codable {
    let kind: IntegrationPlanKind
    let steps: [IntegrationPlanStep]
    let warnings: [String]
    let conflicts: [String]
    let canApply: Bool

    init(_ plan: IntegrationPlan) {
        kind = plan.kind
        steps = plan.steps
        warnings = plan.warnings
        conflicts = plan.conflicts
        canApply = plan.canApply
    }
}

private func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard let text = String(data: data, encoding: .utf8) else { return }
    print(text)
}

private func writeError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}
