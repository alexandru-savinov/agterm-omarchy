import ArgumentParser
import Foundation
import LinuxIntegrations
import agtermCore

struct Integration: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage local agterm integrations (no running app required).",
        subcommands: [Status.self, Install.self, Uninstall.self, OpenCode.self, Omarchy.self]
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

    struct OpenCode: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "opencode", abstract: "Manage the OpenCode hook installation preference."
        )

        enum Action: String, ExpressibleByArgument {
            case enable
        }

        @Argument(help: "Use enable to clear the OpenCode hook opt-out.")
        var action: Action

        @Flag(name: .long, help: "Preview the preference change.")
        var dryRun = false

        @Flag(name: .long, help: "Print the plan or result as JSON.")
        var json = false

        func run() throws {
            let service = IntegrationService()
            let plan = try service.planOpenCodePreference(skip: false)
            try runIntegrationPlan(plan, service: service, dryRun: dryRun, json: json)
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show CLI, hooks, and skill status.")

        @Flag(name: .long, help: "Print a stable JSON status object.")
        var json = false

        @Option(name: .long, help: "Ignored compatibility option; integrations do not use the control socket.")
        var socket: String?

        func run() throws {
            let snapshot = IntegrationService().status(agentActivation: true)
            if json {
                try printJSON(snapshot)
                return
            }
            for item in snapshot.items {
                let path = item.path.map { " (\($0))" } ?? ""
                let label: String
                switch (item.kind, item.agentInstalled, item.state) {
                case (.opencodePlugin, _, _), (_, nil, _): label = item.state.label
                case (_, false?, _): label = "Not installed"
                case (_, true?, .installed): label = "Installed, hooks current"
                case (_, true?, .notInstalled): label = "Installed, hooks missing"
                case (_, true?, _): label = "Installed, hooks \(item.state.label.lowercased())"
                }
                print("\(item.kind.title): \(label)\(path)")
                if !item.detail.isEmpty { print("  \(item.detail)") }
            }
        }
    }

    struct Install: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install or update hooks, the bundled agent skill, or an Omarchy keymap profile."
        )

        @Argument(help: "Integration to install: hooks, skill, or keymap.")
        var integration: String

        @Option(name: .long, help: "Install hooks for just this agent: claude, codex, pi, or opencode.")
        var only: IntegrationHookAgent?

        @OptionGroup var keymap: KeymapProfileOptions

        @Option(name: .long, help: "Use v1 or v2 when detection is unavailable, or skip to opt out of future OpenCode hook installs.")
        var opencodeVersion: String?

        @Flag(name: .long, help: "Preview changes without writing files or running version detection.")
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
            try keymap.validate(for: integration)
            if integration != "hooks", only != nil || opencodeVersion != nil {
                throw ValidationError("--only and --opencode-version require hooks")
            }
            if opencodeVersion != nil, let only, only != .opencode {
                throw ValidationError("--opencode-version requires OpenCode to be selected")
            }
        }

        func run() throws {
            let service = IntegrationService(openCodeVersion: opencodeVersion.flatMap(AgentHooksInstall.OpenCode.Version.init(rawValue:)),
                                             skipOpenCode: opencodeVersion == "skip")
            let plan: IntegrationPlan
            switch integration {
            case "hooks": plan = try service.planAgentHooks(only: only, probeOpenCodeVersion: !dryRun)
            case "skill": plan = try service.planSkill()
            default: plan = try service.planOmarchyKeymap(install: true, configDirectory: keymap.directory)
            }
            try runIntegrationPlan(plan, service: service, dryRun: dryRun, json: json)
        }
    }

    struct Uninstall: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove agterm-owned agent hooks or the Omarchy keymap profile.")

        @Argument(help: "Integration to uninstall: hooks or keymap.")
        var integration: String

        @Option(name: .long, help: "Remove hooks for this agent: claude, codex, pi, or opencode.")
        var only: IntegrationHookAgent?

        @OptionGroup var keymap: KeymapProfileOptions

        @Flag(name: .long, help: "Print the exact plan without changing files.")
        var dryRun = false

        @Flag(name: .long, help: "Print the plan or result as JSON.")
        var json = false

        @Option(name: .long, help: "Ignored compatibility option; integrations do not use the control socket.")
        var socket: String?

        func validate() throws {
            guard ["hooks", "keymap"].contains(integration) else {
                throw ValidationError("integration must be hooks or keymap")
            }
            try keymap.validate(for: integration)
            if integration == "hooks", only == nil { throw ValidationError("uninstall hooks requires --only") }
            if integration == "keymap", only != nil { throw ValidationError("--only requires hooks") }
        }

        func run() throws {
            let service = IntegrationService()
            let plan = try integration == "hooks"
                ? service.planAgentHooks(only: only, install: false)
                : service.planOmarchyKeymap(install: false, configDirectory: keymap.directory)
            try runIntegrationPlan(plan, service: service, dryRun: dryRun, json: json)
        }
    }
}

extension IntegrationHookAgent: ExpressibleByArgument {}

struct KeymapProfileOptions: ParsableArguments {
    @Option(help: "Keymap profile to manage: omarchy.") var profile: String?
    @Option(help: "Override the agterm configuration directory containing keymap.conf.") var configDir: String?

    var directory: URL? { configDir.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    func validate(for integration: String) throws {
        if integration == "keymap" {
            guard profile == "omarchy" else { throw ValidationError("keymap requires --profile omarchy") }
            if configDir == "" { throw ValidationError("--config-dir must not be empty") }
        } else if profile != nil || configDir != nil {
            throw ValidationError("--profile and --config-dir apply to keymap")
        }
    }
}

private func runIntegrationPlan(_ plan: IntegrationPlan, service: IntegrationService,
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
        if json {
            try printJSON(PlanPreview(plan))
        } else {
            print("No changes are needed.")
            for warning in plan.warnings { print("Warning: \(warning)") }
        }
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
        for warning in result.warnings { print("Warning: \(warning)") }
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
