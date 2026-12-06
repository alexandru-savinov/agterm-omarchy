import Foundation
import TOMLDecoder

/// Host-free helpers for installing the agent-status hooks package: idempotent string/JSON/TOML transforms
/// returning the new contents plus a `changed` flag. Plus a mode-preserving write (`writeFile`/`posixMode`) so
/// rewriting a restrictive-mode file (e.g. a chmod-600 `settings.json`) keeps its permissions instead of an
/// atomic rename widening it to 0644. The app side owns copying the bundled scripts and resolving symlinks.
public enum AgentHooksInstall {
    /// The wrapper script the hooks invoke, installed into the script directory.
    public static let wrapperName = "agterm-agent-status.sh"

    /// Codex-specific lifecycle adapter installed beside the generic status wrapper; agent-specific event and
    /// terminal-output knowledge stays in this hook resource, outside agterm's runtime.
    public static let codexWrapperName = "agterm-codex-status.sh"

    /// Claude-specific adapter the Claude hooks invoke instead of the generic wrapper: a worker agent
    /// spawned from inside a session inherits the spawner's `AGTERM_*` environment, so its hooks would repaint
    /// the SPAWNER's row. The adapter answers that ownership question from process topology and delegates,
    /// keeping the Claude-specific knowledge in the hook resource the way the Codex adapter does.
    static let claudeWrapperName = "agterm-claude-status.sh"

    /// The bundled Pi extension's path relative to the agent-status package, and its destination filename.
    public static let piExtensionRelativePath = "pi/agterm-status.ts"
    static let piExtensionName = "agterm-status.ts"

    /// Ownership sentinel in the bundled Pi extension: a reinstall refuses to overwrite an unmarked same-named
    /// extension, preserving a user-authored integration.
    public static let piExtensionMarker = "// agterm-pi-status-extension"

    /// The bundled v1 plugin's path relative to the agent-status package.
    public static let opencodePluginRelativePath = OpenCode.relativePath(version: .v1)
    /// Ownership sentinel identifying an agterm-managed OpenCode v1 plugin.
    public static let opencodePluginMarker = OpenCode.marker(version: .v1)

    /// Versioned paths and ownership policy for OpenCode's auto-discovered status plugins.
    public enum OpenCode {
        /// Supported OpenCode major versions, each with its own plugin entrypoint.
        public enum Version: String, CaseIterable, Sendable {
            case v1, v2

            /// Parses a supported semantic version, optionally prefixed with `opencode ` or `v`.
            public init?(versionOutput: String) {
                guard let major = OpenCode.majorVersion(in: versionOutput) else { return nil }
                self.init(rawValue: "v" + major)
            }
        }

        /// Distinguishes an unsupported major from output that contains no detected version.
        public static func majorVersion(in versionOutput: String) -> String? {
            var output = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "opencode "
            if output.hasPrefix(prefix) { output.removeFirst(prefix.count) }
            let pattern = #"^v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#
            guard output.range(of: pattern, options: .regularExpression) != nil else { return nil }
            if output.hasPrefix("v") { output.removeFirst() }
            return output.split(separator: ".").first.map(String.init)
        }

        /// Plugin path relative to the bundled agent-status package for the selected version.
        public static func relativePath(version: Version) -> String {
            "opencode/" + pluginName(for: version)
        }

        /// Ownership sentinel for the selected plugin version.
        public static func marker(version: Version) -> String {
            version == .v1 ? "// agterm-opencode-status-plugin" : "// agterm-opencode-v2-status-plugin"
        }

        /// Plugin destination in an explicitly resolved configuration directory.
        public static func pluginPath(configurationDirectory: String, version: Version) -> String {
            configurationDirectory + "/plugins/" + pluginName(for: version)
        }

        /// Uses override/XDG precedence; normalizes against `workingDirectory` only when supplied.
        public static func configurationDirectory(home: String, opencodeConfigDirectory: String? = nil,
                                                  xdgConfigHome: String? = nil, workingDirectory: String? = nil) -> String? {
            let path: String
            if let opencodeConfigDirectory {
                guard !opencodeConfigDirectory.isEmpty else { return nil }
                path = opencodeConfigDirectory
            } else {
                let base = xdgConfigHome.flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
                path = base + "/opencode"
            }
            guard let workingDirectory else { return path }
            let absolute = path.hasPrefix("/") ? path : workingDirectory + "/" + path
            return URL(fileURLWithPath: absolute).standardizedFileURL.path
        }

        /// Allows absent destinations or those marked for the selected version, protecting unreadable files.
        public static func mayOverwrite(fileExists: Bool, existingContents: String?, version: Version) -> Bool {
            guard fileExists else { return true }
            return existingContents?.contains(marker(version: version)) == true
        }

        private static func pluginName(for version: Version) -> String {
            version == .v1 ? "agterm-status.js" : "agterm-v2/tui.js"
        }
    }

    /// Antigravity CLI (`agy`) hooks: one named hook in `~/.gemini/config/hooks.json`, whose events the adapter maps.
    public enum Agy {
        /// The adapter every generated command invokes.
        public static let wrapperName = "agterm-agy-status.sh"
        /// The named hook this installer owns in `hooks.json`.
        static let hookName = "agterm-status"
        /// The cookbook recipe's adapter, whose block under the same name an install replaces in place.
        static let cookbookAdapterName = "agy-status-hook.sh"
        /// The actions the adapter, or the cookbook's, takes as its one argument.
        static let actions: Set<String> = ["invocation", "ask", "tool-done", "stop"]

        /// The outcome of merging the named hook into an existing `hooks.json`.
        public enum MergeOutcome: Equatable, Sendable {
            case merged(contents: String)
            case unchanged
            /// The named hook differs from both the generated hook and the published recipe.
            case userOwned
            case unparseable
        }

        /// The config directory agy reads, fixed beneath the home.
        public static func configDirectory(home: String) -> String {
            home + "/.gemini/config"
        }

        /// The named hook's value: PreInvocation is the turn's work (and the answer after a question), PreToolUse on
        /// a prompt tool its prompt, Stop its end.
        private static func hookBlock(wrapper: String, timeout: Int) -> [String: Any] {
            return [
                "PreInvocation": [handler(wrapper, "invocation", timeout: timeout)],
                "PreToolUse": [["matcher": "ask_question|ask_permission", "hooks": [handler(wrapper, "ask", timeout: timeout)]]],
                "Stop": [handler(wrapper, "stop", timeout: timeout)],
            ]
        }

        private static func handler(_ wrapper: String, _ action: String, timeout: Int) -> [String: Any] {
            ["type": "command", "command": wrapper + " " + action, "timeout": timeout]
        }

        /// Merge the named hook while preserving every other named hook. Adapter paths can move,
        /// but a user change to the generated block or published recipe makes the block user-owned.
        public static func mergeHooks(existing: String?, scriptDir: String) -> MergeOutcome {
            guard var root = try? parsedObject(existing) else { return .unparseable }
            let wrapper = shellQuote(scriptDir + "/" + wrapperName)
            let block = hookBlock(wrapper: wrapper, timeout: AgentHooksInstall.statusHookTimeout)
            if let current = root[hookName] {
                if serialize([hookName: current]) == serialize([hookName: block]) { return .unchanged }
                guard let existingBlock = current as? [String: Any] else { return .userOwned }
                let generated = adapterShape(block, key: "command", wrapper: wrapperName, actions: actions)
                let installed = adapterShape(existingBlock, key: "command", wrapper: wrapperName, actions: actions)
                guard (installed != nil && installed == generated) || matchesCookbook(existingBlock) else { return .userOwned }
            }
            root[hookName] = block
            return .merged(contents: serialize(root, escapingSlashes: false))
        }

        private static func matchesCookbook(_ block: [String: Any]) -> Bool {
            var recipe = hookBlock(wrapper: cookbookAdapterName, timeout: 5)
            recipe["PostToolUse"] = [["matcher": "", "hooks": [handler(cookbookAdapterName, "tool-done", timeout: 5)]]]
            return adapterShape(block, key: "command", wrapper: cookbookAdapterName, actions: actions) == serialize(recipe)
        }
    }

    /// An adapter invocation is a bare or shell-quoted path followed by exactly one recognized action.
    private static func adapterCommand(_ command: String, wrapper: String, actions: Set<String>) -> (path: String, action: String)? {
        guard let space = command.lastIndex(of: " ") else { return nil }
        let action = String(command[command.index(after: space)...])
        guard actions.contains(action) else { return nil }
        let filename = Substring(wrapper)
        let token = command[..<space]
        var path = token
        if path.first == "'", path.last == "'", path.count > 1 {
            let unquoted = path.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
            guard shellQuote(unquoted) == String(token), unquoted.split(separator: "/").last == filename else { return nil }
            return (String(token), action)
        }
        var rejected = "'\";|&`<>()\n \t"
        if path.first == "\"", path.last == "\"", path.count > 1 {
            path = path.dropFirst().dropLast()
            rejected.removeLast(2)
        }
        guard !path.contains(where: { rejected.contains($0) }), path.split(separator: "/").last == filename else { return nil }
        // Preserve the quoting of shell expressions. For example, only some forms expand $HOME.
        let usesShellSyntax = path.first == "~" || path.first == "#" || path.contains { "$\\*?[]{}=".contains($0) }
        return (usesShellSyntax ? String(token) : shellQuote(String(path)), action)
    }

    /// Ignore the adapter directory only when all recognized invocations point to the same path.
    private static func adapterShape(_ object: [String: Any], key: String, wrapper: String, actions: Set<String>) -> String? {
        var paths = Set<Data>()
        func normalized(_ dictionary: [String: Any]) -> [String: Any] {
            var result = dictionary
            for (field, value) in dictionary {
                if field == key, let command = value as? String,
                   let adapter = adapterCommand(command, wrapper: wrapper, actions: actions) {
                    paths.insert(Data(adapter.path.utf8))
                    result[field] = "\(wrapper) \(adapter.action)"
                } else if let nested = value as? [String: Any] {
                    result[field] = normalized(nested)
                } else if let entries = value as? [[String: Any]] {
                    result[field] = entries.map(normalized)
                }
            }
            return result
        }
        let shape = normalized(object)
        return paths.count == 1 ? serialize(shape) : nil
    }

    /// GitHub Copilot CLI hooks: one agterm-owned file among the `*.json` files Copilot loads from its `hooks`
    /// directory, whose events the adapter maps.
    public enum Copilot {
        /// The adapter every generated command invokes.
        public static let wrapperName = "agterm-copilot-status.sh"
        /// The hooks file this installer owns.
        public static let fileName = "agterm-status.json"
        /// The cookbook recipe's hooks file, removed by an install while it is the recipe exactly as published.
        public static let cookbookFileName = "copilot-status-hooks.json"
        /// The actions the adapter takes as its one argument.
        static let actions: Set<String> = ["work", "ask", "stop", "end"]

        /// The outcome of writing the hooks file over an existing one.
        public enum MergeOutcome: Equatable, Sendable {
            case merged(contents: String)
            case unchanged
            /// The file differs from the generated hooks.
            case userOwned
            case unparseable
        }

        /// The config directory Copilot reads when `COPILOT_HOME` names none.
        public static func configDirectory(home: String) -> String {
            home + "/.copilot"
        }

        /// home resolves a `COPILOT_HOME` value as `Codex.home` resolves `CODEX_HOME`, nil for the default `~/.copilot`.
        public static func home(copilotHome: String?, workingDirectory: String) -> String? {
            Codex.home(codexHome: copilotHome, workingDirectory: workingDirectory)
        }

        /// The hooks file: a prompt and every finished tool are work, a permission prompt blocked, the main
        /// agent's stop completed, and the session's end idle unless a `-p` run completed.
        static func hooksFile(scriptDir: String) -> [String: Any] {
            let wrapper = shellQuote(scriptDir + "/" + wrapperName)
            func handler(_ action: String, matcher: String? = nil) -> [[String: Any]] {
                var entry: [String: Any] = ["type": "command", "bash": wrapper + " " + action, "timeoutSec": AgentHooksInstall.statusHookTimeout]
                entry["matcher"] = matcher
                return [entry]
            }
            return ["version": 1, "hooks": [
                "userPromptSubmitted": handler("work"),
                "postToolUse": handler("work"),
                "postToolUseFailure": handler("work"),
                "notification": handler("ask", matcher: "permission_prompt"),
                "agentStop": handler("stop"),
                "sessionEnd": handler("end"),
            ]]
        }

        /// Rewrite the generated hooks file when the adapter moves. A change to the rest of the file is user-owned.
        public static func mergeHooks(existing: String?, scriptDir: String) -> MergeOutcome {
            let generated = hooksFile(scriptDir: scriptDir)
            let contents = serialize(generated, escapingSlashes: false)
            guard let existing, !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .merged(contents: contents)
            }
            guard let root = try? parsedObject(existing) else { return .unparseable }
            if serialize(root, escapingSlashes: false) == contents { return .unchanged }
            guard let installed = adapterShape(root, key: "bash", wrapper: wrapperName, actions: actions),
                  installed == adapterShape(generated, key: "bash", wrapper: wrapperName, actions: actions) else { return .userOwned }
            return .merged(contents: contents)
        }

        /// isCookbookFile is true when `text` is the cookbook recipe's hooks file as published, events, matcher and timeouts
        /// included, so a recipe the user adjusted is never moved aside.
        public static func isCookbookFile(_ text: String) -> Bool {
            guard let root = try? parsedObject(text) else { return false }
            return serialize(root) == serialize(cookbookRecipe)
        }

        /// callsAgtermWrapper is true when `text` runs agterm's generic status wrapper or this adapter anywhere, so a file
        /// holding it would post statuses beside the installed hooks.
        public static func callsAgtermWrapper(_ text: String) -> Bool {
            text.contains(AgentHooksInstall.wrapperName) || text.contains(wrapperName)
        }

        private static var cookbookRecipe: [String: Any] {
            func handler(_ arguments: String, matcher: String? = nil) -> [[String: Any]] {
                var entry: [String: Any] = ["type": "command", "timeoutSec": 5,
                                            "bash": "$HOME/.config/agterm/agent-status/" + AgentHooksInstall.wrapperName + " " + arguments]
                entry["matcher"] = matcher
                return [entry]
            }
            return ["version": 1, "hooks": [
                "userPromptSubmitted": handler("active --blink"),
                "postToolUse": handler("active --blink"),
                "agentStop": handler("completed --auto-reset"),
                "notification": handler("blocked", matcher: "permission_prompt"),
            ]]
        }

    }

    public enum Codex {
        /// home resolves a `CODEX_HOME` value to Codex's root, nil for the default `~/.codex`: unset, empty, or no
        /// absolute `workingDirectory`. A relative value joins `workingDirectory`, never expanded.
        public static func home(codexHome: String?, workingDirectory: String) -> String? {
            guard let codexHome, !codexHome.isEmpty, workingDirectory.hasPrefix("/") else { return nil }
            let absolute = codexHome.hasPrefix("/") ? codexHome : workingDirectory + "/" + codexHome
            return URL(fileURLWithPath: absolute).standardizedFileURL.path
        }
    }

    /// The shell integration scripts sourced from the user's rc files / config.fish, relative to the script
    /// directory.
    public static let integrationRelativePath = "shell/integration.sh"
    public static let fishIntegrationRelativePath = "shell/integration.fish"

    /// Sentinel opening the installer-baked AGTERMCTL block; a re-bake replaces it instead of duplicating it.
    static let agtermctlMarker = "# >>> agterm agtermctl path (installer-baked) >>>"

    /// Marker lines bracketing the agterm-managed block in a shell rc file; the opening marker is also the
    /// idempotency probe (present → already installed).
    public static let rcMarkerBegin = "# >>> agterm agent-status >>>"
    public static let rcMarkerEnd = "# <<< agterm agent-status <<<"

    /// The Claude Code hook events the merge installs, paired with the state (plus flags) each maps to.
    /// `UserPromptSubmit` and `PostToolUse` both set `active` — the latter after every tool run, so the status
    /// returns to `active` when work RESUMES after a `blocked` permission prompt: Claude Code has no
    /// "permission answered" event, and the gated tool's `PreToolUse` fired BEFORE `blocked` was set, so its
    /// `PostToolUse` is the first hook afterwards. `PermissionRequest` sets `blocked` as the prompt opens.
    /// `Notification[permission_prompt]` fires only once the prompt has waited about six seconds with no
    /// keystroke, and stays for the sandboxed network prompt, which `PermissionRequest` does not cover.
    /// `Notification` alone carries a matcher, and only `Stop`→`completed` passes `--auto-reset` (it clears
    /// on visit); the rest stay keep-state.
    static let claudeHooks: [(event: String, matcher: String?, state: String)] = [
        ("UserPromptSubmit", nil, "active --blink"),
        ("PostToolUse", nil, "active --blink"),
        ("Stop", nil, "completed --auto-reset"),
        ("PermissionRequest", nil, "blocked"),
        ("Notification", "permission_prompt", "blocked"),
    ]

    /// Codex lifecycle events paired with actions the installed Codex hook understands; the adapter, not
    /// agterm's runtime, owns the event-to-status behavior and the Auto Review workaround.
    static let codexHooks: [(event: String, action: String)] = [
        ("SessionStart", "session-start"),
        ("UserPromptSubmit", "user-prompt-submit"),
        ("PreToolUse", "pre-tool-use"),
        ("PostToolUse", "post-tool-use"),
        ("PermissionRequest", "permission-request"),
        ("Stop", "stop"),
    ]

    /// statusHookTimeout is the seconds an agent gives one generated status hook before cancelling it; the
    /// agent's action goes ahead either way. Claude Code and Codex otherwise wait 600 s.
    static let statusHookTimeout = 5

    /// The destination directory for Pi's auto-discovered global extensions.
    static func piExtensionDirectory(home: String) -> String {
        home + "/.pi/agent/extensions"
    }

    public static func piExtensionPath(home: String) -> String {
        piExtensionDirectory(home: home) + "/" + piExtensionName
    }

    /// Whether the Pi extension destination is safe to replace: absent is safe, an existing file must carry the
    /// agterm ownership marker, and an unreadable one counts as user-owned.
    public static func mayOverwritePiExtension(fileExists: Bool, existingContents: String?) -> Bool {
        guard fileExists else { return true }
        guard let existingContents else { return false }
        return existingContents.contains(piExtensionMarker)
    }

    /// Installed OpenCode plugin path beneath the supplied home; `version` defaults to `.v1`.
    public static func opencodePluginPath(home: String, version: OpenCode.Version = .v1) -> String {
        OpenCode.pluginPath(configurationDirectory: home + "/.config/opencode", version: version)
    }

    /// Allows absent or marked plugins, protecting unreadable files; `version` defaults to `.v1`.
    public static func mayOverwriteOpenCodePlugin(fileExists: Bool, existingContents: String?, version: OpenCode.Version = .v1) -> Bool {
        OpenCode.mayOverwrite(fileExists: fileExists, existingContents: existingContents, version: version)
    }

    /// Thrown by `mergeClaudeSettings` when the existing `settings.json` is non-empty but not a valid JSON
    /// object: the installer refuses to overwrite a hand-maintained file it cannot safely parse.
    public enum MergeError: Error { case malformedExistingSettings }

    /// merge the agent-status hooks into an existing Claude Code `settings.json`.
    ///
    /// `existing` is the current contents (nil/empty = start from a fresh object). Returns the new JSON and
    /// whether it differs; idempotent — hooks already present (detected by the adapter command) return the
    /// input with `changed == false` unless one matching the generated command exactly lacks a `timeout`,
    /// which then gets one in place. Unrelated hooks and keys are preserved; invalid JSON, and a `hooks` or
    /// written-event value of the wrong shape, throw rather than overwrite what could not be read. Entries a
    /// PRIOR install pointed straight at the generic wrapper are migrated onto the Claude adapter first, so
    /// the ownership guard reaches an existing install rather than only a fresh one.
    public static func mergeClaudeSettings(
        existing: String?, scriptDir: String, recognizeGuardedLauncher: Bool = false
    ) throws -> (json: String, changed: Bool) {
        let command = wrapperCommand(scriptDir: scriptDir)
        var root = try parsedObject(existing)

        var hooks = try claudeHooksObject(root)
        var didChange = migrateClaudeEntriesToAdapter(&hooks, scriptDir: scriptDir)
        if addClaudeHookTimeouts(&hooks, scriptDir: scriptDir) { didChange = true }
        for hook in claudeHooks {
            var entries = hooks[hook.event] as? [[String: Any]] ?? [] // shape already checked above
            if entries.contains(where: { entryUsesWrapper($0, scriptDir: scriptDir) }) ||
                (recognizeGuardedLauncher && entries.contains { entry in
                    claudeMatcherMatches(entry, hook.matcher) &&
                        (entry["hooks"] as? [[String: Any]])?.contains {
                            isGuardedClaudeCommand($0, state: hook.state)
                        } == true
                }) {
                continue
            }
            entries.append(hookEntry(command: command, state: hook.state, matcher: hook.matcher))
            hooks[hook.event] = entries
            didChange = true
        }
        if !didChange {
            return (existing ?? "", false)
        }
        root["hooks"] = hooks
        return (serialize(root), true)
    }

    /// Configure one profile with an installed, guarded launcher. Match generated commands exactly so a
    /// third-party hook mentioning the launcher, or an entry the user has customized, keeps its behavior.
    public static func configureClaudeSettings(
        existing: String?, scriptDir: String, guardedExecutable: String, install: Bool,
        originalBackup: String? = nil
    ) throws -> (json: String, changed: Bool) {
        var root = try parsedObject(existing)
        var hooks = try claudeHooksObject(root)
        let originalHooks = (try? parsedObject(originalBackup))?["hooks"] as? [String: Any]
        var changed = false
        for hook in claudeHooks {
            let command = guardedClaudeCommand(guardedExecutable, state: hook.state)
            let generic = shellQuote(wrapperPath(scriptDir: scriptDir)) + " "
            var legacy = [wrapperCommand(scriptDir: scriptDir) + hook.state, generic + hook.state]
            if hook.event == "UserPromptSubmit" { legacy.append(generic + "active") }
            let original = hooks[hook.event] as? [[String: Any]] ?? []
            var keptLauncher = false
            var entries = original.compactMap { entry -> [String: Any]? in
                guard claudeMatcherMatches(entry, hook.matcher),
                      let commands = entry["hooks"] as? [[String: Any]] else { return entry }
                var addedTimeout = false
                let kept = commands.compactMap { item -> [String: Any]? in
                    if legacy.contains(where: { isClaudeCommand(item, $0) }) { return nil }
                    guard isGuardedClaudeCommand(item, state: hook.state) else { return item }
                    guard install, !keptLauncher, isClaudeCommand(item, command) else { return nil }
                    keptLauncher = true
                    guard item["timeout"] == nil else { return item }
                    var updated = item
                    updated["timeout"] = statusHookTimeout
                    addedTimeout = true
                    return updated
                }
                guard addedTimeout || kept.count != commands.count else { return entry }
                changed = true
                if kept.isEmpty, Set(entry.keys).isSubset(of: ["matcher", "hooks"]) { return nil }
                var updated = entry
                updated["hooks"] = kept
                return updated
            }
            if install, !keptLauncher {
                entries.append(hookEntry(command: command, state: "", matcher: hook.matcher))
                changed = true
            }
            if !entries.isEmpty || !original.isEmpty {
                let wasEmpty = (originalHooks?[hook.event] as? [Any])?.isEmpty == true
                hooks[hook.event] = entries.isEmpty && !wasEmpty ? nil : entries
            }
        }
        guard changed else { return (existing ?? "", false) }
        root["hooks"] = hooks.isEmpty && originalHooks?.isEmpty != true ? nil : hooks
        return (serialize(root), true)
    }

    private static func guardedClaudeCommand(_ executable: String, state: String) -> String {
        let quoted = shellQuote(executable)
        return "[ -x \(quoted) ] || exit 0; exec \(quoted) \(state)"
    }

    private static func claudeMatcherMatches(_ entry: [String: Any], _ matcher: String?) -> Bool {
        if let matcher { return entry["matcher"] as? String == matcher }
        return entry["matcher"] == nil
    }

    private static func isClaudeCommand(_ item: [String: Any], _ command: String) -> Bool {
        var fields = item
        if let timeout = fields.removeValue(forKey: "timeout"), timeout as? Int != statusHookTimeout { return false }
        return (fields as? [String: String]) == ["type": "command", "command": command]
    }

    private static func isGuardedClaudeCommand(_ item: [String: Any], state: String) -> Bool {
        let prefix = "[ -x "
        let separator = " ] || exit 0; exec "
        let suffix = " " + state
        guard let command = item["command"] as? String, isClaudeCommand(item, command),
              command.hasPrefix(prefix), command.hasSuffix(suffix) else { return false }
        // The generated command quotes the same path twice. The midpoint identifies the first
        // occurrence even when a custom prefix contains the shell separator text.
        let body = command.dropFirst(prefix.count).dropLast(suffix.count)
        let quotedLength = (body.count - separator.count) / 2
        guard quotedLength > 2 else { return false }
        let quoted = body.prefix(quotedLength)
        guard quoted.first == "'", quoted.last == "'" else { return false }
        let path = quoted.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
        let system = "/usr/bin/agterm-agent-status"
        let personal = path.hasPrefix("/") && path.hasSuffix("/lib/agterm/bin/agterm-agent-status")
        return (path == system || personal) && guardedClaudeCommand(path, state: state) == command
    }

    /// append the marker-guarded `source` line for the shell integration to a shell rc file.
    ///
    /// Returns the new contents and whether anything was appended; idempotent — a begin marker already present
    /// returns `existing` with `changed == false`.
    public static func appendShellRC(existing: String, scriptDir: String, scriptName: String = integrationRelativePath) -> (contents: String, changed: Bool) {
        if existing.contains(rcMarkerBegin) {
            return (existing, false)
        }
        let source = "source \(shellQuote(scriptDir + "/" + scriptName))"
        var block = rcMarkerBegin + "\n" + source + "\n" + rcMarkerEnd + "\n"
        if existing.isEmpty {
            return (block, true)
        }
        // ensure exactly one blank line between prior content and the block
        var prefix = existing
        if !prefix.hasSuffix("\n") {
            prefix += "\n"
        }
        block = "\n" + block
        return (prefix + block, true)
    }

    /// The result of merging the Codex hooks into `~/.codex/config.toml`, decided by parsing the file with
    /// `TOMLDecoder` before touching it.
    public enum CodexMergeOutcome: Equatable {
        /// The hooks block was added (and any stale `codex-notify.sh` notify line removed) — write `contents`.
        case merged(contents: String)
        /// The file already carries the current agterm hooks block — nothing to do.
        case unchanged
        /// The file already defines its OWN `hooks` — appending ours would duplicate (array-of-tables form) or
        /// break (compact form) them, so the merge is skipped; point the user at the docs for a manual merge.
        case hooksExist
        /// The existing file is not valid TOML — leave it untouched and point at the docs for a manual add.
        case unparseable
    }

    /// merge the Codex lifecycle-status hooks into an existing `~/.codex/config.toml` (`existing` empty = no
    /// file yet). The decision is made by PARSING with `TOMLDecoder` rather than string-matching, which is what
    /// keeps the merge safe: marker present → upgrade an older managed block to the currently installed Codex
    /// adapter, preserving Codex's trailing hook trust-state tables, else `.unchanged`; not valid TOML →
    /// `.unparseable`; already defines `hooks` → `.hooksExist`; otherwise `.merged`, appending the
    /// marker-guarded `[[hooks.*]]` array-of-tables at end-of-file (valid because no existing `hooks` was
    /// found) and removing a stale top-level `notify` ONLY when its PARSED value points at the retired
    /// `codex-notify.sh`, so a comment merely naming the file, or the user's own notifier, is never touched.
    /// The surgical append/removal preserves the user's comments and layout.
    public static func mergeCodexConfig(existing: String, scriptDir: String) -> CodexMergeOutcome {
        let markers = codexMarkers(in: existing)
        if !markers.begins.isEmpty || !markers.ends.isEmpty {
            let outcome = configureCodexConfig(existing: existing, scriptDir: scriptDir, install: true)
            return outcome == .hooksExist ? .unchanged : outcome
        }
        guard let probe = codexConfigProbe(existing) else { return .unparseable }
        guard !probe.hooksPresent else { return .hooksExist }
        let base = removingLegacyCodexNotify(from: existing, scriptDir: scriptDir, probe: probe)
        return .merged(contents: appendCodexBlock(to: base, scriptDir: scriptDir))
    }

    /// Configure the same lifecycle block through the reversible Linux activation command.
    /// An existing array-of-tables can accept more entries if the combined TOML still parses.
    /// Keep the original text, including custom notify commands and separate hooks.json files.
    public static func configureCodexConfig(existing: String, scriptDir: String,
                                            install: Bool) -> CodexMergeOutcome {
        let (lines, begins, ends) = codexMarkers(in: existing)
        if begins.isEmpty, ends.isEmpty {
            guard install else { return .unchanged }
            guard let probe = codexConfigProbe(existing) else { return .unparseable }
            let base = removingLegacyCodexNotify(from: existing, scriptDir: scriptDir, probe: probe)
            let merged = appendCodexBlock(to: base, scriptDir: scriptDir)
            return codexConfigProbe(merged) == nil ? .hooksExist : .merged(contents: merged)
        }
        guard begins.count == 1, ends.count == 1, let begin = begins.first, let end = ends.first,
              begin < end else { return .hooksExist }
        guard codexConfigProbe(existing) != nil else { return .unparseable }

        let body = lines[(begin + 1)..<end]
        // Codex may write trust tables inside the markers. Leave those tables and everything after
        // them intact. Fields added to a generated hook group make that block user-edited.
        let trustStart = body.indices.first {
            let line = lines[$0].trimmingCharacters(in: .whitespaces)
            return line == "[hooks.state]" || line.hasPrefix("[hooks.state.")
        } ?? end
        let definitions = lines[(begin + 1)..<trustStart].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let current = codexHooksBlock(scriptDir: scriptDir)
        guard definitions == current || isLegacyCodexBlock(definitions, scriptDir: scriptDir) else {
            return .hooksExist
        }
        let updated: String
        if install {
            guard definitions != current else { return .unchanged }
            let newline = String(existing[lines[begin].endIndex])
            let replacement = current.replacingOccurrences(of: "\n", with: newline)
            updated = String(existing[..<lines[begin + 1].startIndex]) + replacement + newline
                + (trustStart < end ? newline : "") + existing[lines[trustStart].startIndex...]
        } else {
            let start = begin > 0 && lines[begin - 1].isEmpty ? begin - 1 : begin
            let afterEnd = lines[end].endIndex == existing.endIndex
                ? existing.endIndex : existing.index(after: lines[end].endIndex)
            updated = String(existing[..<lines[start].startIndex])
                + existing[lines[trustStart].startIndex..<lines[end].startIndex] + existing[afterEnd...]
        }
        return codexConfigProbe(updated) == nil ? .unparseable : .merged(contents: updated)
    }

    private static func codexMarkers(in contents: String) -> (lines: [Substring], begins: [Int], ends: [Int]) {
        let lines = codexLines(contents)
        // A prefix ending inside a multiline TOML value cannot parse as a complete document.
        let markers = lines.indices.filter { index in
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            return (line == rcMarkerBegin || line == rcMarkerEnd)
                && codexConfigProbe(String(contents[..<lines[index].startIndex])) != nil
        }
        let begins = markers.filter { lines[$0].trimmingCharacters(in: .whitespaces) == rcMarkerBegin }
        return (lines, begins, markers.filter { !begins.contains($0) })
    }

    private static func codexLines(_ contents: String) -> [Substring] {
        contents.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
    }

    public static func codexHooksAreDisabled(in contents: String) -> Bool {
        codexConfigProbe(contents)?.hooksEnabled == false
    }

    public static func codexHooksConflict(withJSON data: Data, scriptDir: String) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any] else { return false }
        let wrapper = shellQuote(codexWrapperPath(scriptDir: scriptDir))
        return codexHooks.contains { hook in
            guard let groups = hooks[hook.event] as? [[String: Any]] else { return false }
            return groups.contains { group in
                let entries = group["hooks"] as? [[String: Any]] ?? []
                return entries.contains { $0["command"] as? String == wrapper + " " + hook.action }
            }
        }
    }

    private static func codexConfigProbe(_ contents: String) -> CodexConfigProbe? {
        let input = contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : contents
        return try? TOMLDecoder().decode(CodexConfigProbe.self, from: input)
    }

    private static func isLegacyCodexBlock(_ definitions: String, scriptDir: String) -> Bool {
        // These were generated before the dedicated Codex adapter shipped.
        let actions = ["idle", "active --blink", "active --blink", "active --blink", "blocked", "completed --auto-reset"]
        let wrapper = shellQuote(wrapperPath(scriptDir: scriptDir))
        let legacy = Set(zip(codexHooks, actions).map {
            codexHookDefinition(event: $0.0.event, command: wrapper + " " + $0.1, timeout: nil)
        })
        return definitions.components(separatedBy: "\n\n").allSatisfy(legacy.contains)
    }

    private struct CodexFeatures: Decodable {
        let hooks: Bool?
        let codexHooks: Bool?

        private enum CodingKeys: String, CodingKey {
            case hooks
            case codexHooks = "codex_hooks"
        }
    }

    // The top-level keys the merge cares about (Codable ignores every other). `hooksPresent` is a presence
    // check across any hooks shape; `notify` is the top-level notify program (array-of-argv or a bare string),
    // so the retired codex-notify.sh is recognized by its PARSED value, not a fragile line match.
    private struct CodexConfigProbe: Decodable {
        let hooksPresent: Bool
        let notify: [String]
        let hooksEnabled: Bool?

        private enum CodingKeys: String, CodingKey { case hooks, notify, features }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hooksPresent = container.contains(.hooks)
            let features = try? container.decode(CodexFeatures.self, forKey: .features)
            hooksEnabled = features?.hooks ?? features?.codexHooks
            if let array = try? container.decodeIfPresent([String].self, forKey: .notify) {
                notify = array
            } else if let single = try? container.decodeIfPresent(String.self, forKey: .notify) {
                notify = [single]
            } else {
                notify = []
            }
        }
    }

    // append the marker-guarded Codex hooks block, one blank line after any prior content.
    private static func appendCodexBlock(to text: String, scriptDir: String) -> String {
        let newline = String(text.first { $0 == "\n" || $0 == "\r\n" } ?? "\n")
        let definitions = codexHooksBlock(scriptDir: scriptDir).replacingOccurrences(of: "\n", with: newline)
        let block = [rcMarkerBegin, definitions, rcMarkerEnd, ""].joined(separator: newline)
        if text.isEmpty { return block }
        var prefix = text
        if prefix.last != "\n", prefix.last != "\r\n" { prefix += newline }
        return prefix + newline + block
    }

    // The retired installer wrote one absolute executable with no arguments. Confirm that deleting
    // the candidate line removes the parsed top-level assignment, even if a string contains a copy.
    private static func removingLegacyCodexNotify(from text: String, scriptDir: String, probe: CodexConfigProbe) -> String {
        guard probe.notify == [scriptDir + "/codex-notify.sh"] else { return text }
        let lines = codexLines(text)
        for index in lines.indices where codexConfigProbe(String(lines[index]))?.notify == probe.notify {
            let end = index + 1 < lines.count ? lines[index + 1].startIndex : text.endIndex
            let updated = String(text[..<lines[index].startIndex]) + text[end...]
            if codexConfigProbe(updated)?.notify.isEmpty == true { return updated }
        }
        return text
    }

    /// bake `toolPath` — the bundled `agtermctl` — into an installed wrapper, replacing the block a previous
    /// install left behind. The `-x` test sits INSIDE the unset branch so an explicit override is never
    /// second-guessed; the wrapper's own header owns why the PATH rung has to stay reachable.
    public static func bakeAgtermctlPath(into text: String, toolPath: String) -> String {
        let block = agtermctlBlockLines(toolPath: toolPath)
        return insertAfterShebang(stripBakedBlock(from: text, bodyLines: block.count - 1), lines: block)
    }

    // the baked block, marker line first.
    private static func agtermctlBlockLines(toolPath: String) -> [String] {
        [
            agtermctlMarker,
            "if [ -z \"${AGTERMCTL:-}\" ]; then",
            "  AGTERMCTL=\(shellQuote(toolPath))",
            "  [ -x \"$AGTERMCTL\" ] || AGTERMCTL=\"$(command -v agtermctl || true)\"",
            "fi",
        ]
    }

    // drop a previously baked block: the marker plus `bodyLines` lines below it. `bodyLines` measures the block
    // being WRITTEN, so an older build's block of another length mis-strips; safe only because
    // `copyBundledFolder` re-copies the pristine wrapper first, leaving no marker to match.
    private static func stripBakedBlock(from text: String, bodyLines: Int) -> String {
        var result: [String] = []
        var skip = 0
        for line in text.components(separatedBy: "\n") {
            if skip > 0 { skip -= 1; continue }
            if line == agtermctlMarker { skip = bodyLines; continue }
            result.append(line)
        }
        return result.joined(separator: "\n")
    }

    private static func insertAfterShebang(_ text: String, lines block: [String]) -> String {
        var lines = text.components(separatedBy: "\n")
        let insertAt = lines.first?.hasPrefix("#!") == true ? 1 : 0
        lines.insert(contentsOf: block, at: insertAt)
        return lines.joined(separator: "\n")
    }

    /// derive a backup path by appending `.bak` to the full path, extension intact (`settings.json.bak`).
    public static func backupPath(for path: String) -> String {
        path + ".bak"
    }

    /// the absolute wrapper-script path the installed hooks invoke (`<scriptDir>/agterm-agent-status.sh`); the
    /// caller's hook entry appends the state.
    static func wrapperPath(scriptDir: String) -> String {
        scriptDir + "/" + wrapperName
    }

    static func codexWrapperPath(scriptDir: String) -> String {
        scriptDir + "/" + codexWrapperName
    }

    static func claudeWrapperPath(scriptDir: String) -> String {
        scriptDir + "/" + claudeWrapperName
    }

    /// render the `~/.codex/config.toml` `[[hooks.*]]` block the installer merges in, wiring Codex's lifecycle
    /// events to the indicator. `site/docs.html#codex-hooks-manual` reproduces this block for the cases the
    /// merge declines, and nothing checks the two against each other.
    /// The wrapper's absolute path is baked into each command — shell-quoted (so a path with spaces stays one
    /// token) inside a TOML basic string — so the hook fires without the CLI on PATH.
    static func codexHooksBlock(scriptDir: String) -> String {
        let wrapper = shellQuote(codexWrapperPath(scriptDir: scriptDir))
        return codexHooks.map { hook in
            codexHookDefinition(event: hook.event, command: wrapper + " " + hook.action)
        }.joined(separator: "\n\n")
    }

    private static func codexHookDefinition(event: String, command: String, timeout: Int? = statusHookTimeout) -> String {
        """
        [[hooks.\(event)]]
        [[hooks.\(event).hooks]]
        type = "command"
        command = \(tomlBasicString(command))
        """ + (timeout.map { "\ntimeout = \($0)" } ?? "")
    }

    /// the POSIX permission bits of the file at `path`, or nil when it is absent or unreadable — captured
    /// before a mode-preserving rewrite.
    public static func posixMode(ofFile path: String) -> NSNumber? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.posixPermissions] as? NSNumber
    }

    /// write `text` to `path` atomically, then re-apply `posixMode` when non-nil: the atomic write renames a
    /// fresh 0644 temp over the target, which would otherwise widen a restrictive mode (e.g. a chmod-600
    /// secret). A nil `posixMode` leaves the new file's default permissions.
    public static func writeFile(_ text: String, toPath path: String, posixMode: NSNumber?) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        if let posixMode {
            try FileManager.default.setAttributes([.posixPermissions: posixMode], ofItemAtPath: path)
        }
    }

    private static func wrapperCommand(scriptDir: String) -> String {
        shellQuote(claudeWrapperPath(scriptDir: scriptDir)) + " "
    }

    // repoint an EARLIER install's four entries from the generic wrapper at the Claude adapter, returning
    // whether anything moved. Without it the guard would reach fresh installs only: the merge below skips an
    // event whose entries already invoke us, and the Claude side has no refresh path (`refreshManagedCodexBlock`
    // is Codex-only), so an existing settings.json would keep its unguarded entries forever.
    //
    // The match is BYTE-EXACT against the command this installer generates for that same event — the quoted
    // wrapper path plus the state — which is what makes the rewrite safe: an entry carrying extra flags and a
    // user's own hook that merely mentions the wrapper both fail the comparison and are left alone, and only
    // the command string is replaced, so a matcher and any sibling keys survive. One hand edit is NOT left
    // alone: deleting `--blink` from UserPromptSubmit reproduces the pre-`a9e678d9` form byte for byte, so it
    // migrates and the flag returns; the installer's `.bak` is the recovery.
    // Idempotent, because a migrated entry names the adapter and no longer matches.
    private static func migrateClaudeEntriesToAdapter(_ hooks: inout [String: Any], scriptDir: String) -> Bool {
        let generated = shellQuote(wrapperPath(scriptDir: scriptDir)) + " "
        let replacement = wrapperCommand(scriptDir: scriptDir)
        var didChange = false
        for hook in claudeHooks {
            guard var entries = hooks[hook.event] as? [[String: Any]] else { continue }
            // the states this installer EVER generated for the event, current form first. UserPromptSubmit
            // predates the --blink promotion (a9e678d9) and an install from that window — source builds only,
            // no tag carries the bare form — still holds `active`; every other event has a single historical
            // form. A stale state migrates onto the adapter AND the current state in one rewrite.
            let generatedStates = hook.event == "UserPromptSubmit" ? [hook.state, "active"] : [hook.state]
            var eventChanged = false
            for index in entries.indices {
                guard var commands = entries[index]["hooks"] as? [[String: Any]] else { continue }
                var entryChanged = false
                for slot in commands.indices where generatedStates.contains(where: { commands[slot]["command"] as? String == generated + $0 }) {
                    commands[slot]["command"] = replacement + hook.state
                    entryChanged = true
                }
                if entryChanged {
                    entries[index]["hooks"] = commands
                    eventChanged = true
                }
            }
            if eventChanged {
                hooks[hook.event] = entries
                didChange = true
            }
        }
        return didChange
    }

    // add `timeout` to every entry this installer generated without one, returning whether anything changed.
    // claude code otherwise waits up to 600 s on a status write the agent's turn does not need. a command is
    // ours only when it matches the generated one byte for byte, and a timeout the user set is kept.
    private static func addClaudeHookTimeouts(_ hooks: inout [String: Any], scriptDir: String) -> Bool {
        let command = wrapperCommand(scriptDir: scriptDir)
        var didChange = false
        for hook in claudeHooks {
            guard var entries = hooks[hook.event] as? [[String: Any]] else { continue }
            var eventChanged = false
            for index in entries.indices {
                guard var commands = entries[index]["hooks"] as? [[String: Any]] else { continue }
                var entryChanged = false
                for slot in commands.indices
                where commands[slot]["command"] as? String == command + hook.state && commands[slot]["timeout"] == nil {
                    commands[slot]["timeout"] = statusHookTimeout
                    entryChanged = true
                }
                if entryChanged {
                    entries[index]["hooks"] = commands
                    eventChanged = true
                }
            }
            if eventChanged {
                hooks[hook.event] = entries
                didChange = true
            }
        }
        return didChange
    }

    // a single Claude hook entry: { (matcher?), hooks: [{ type: command, command, timeout }] }.
    private static func hookEntry(command: String, state: String, matcher: String?) -> [String: Any] {
        var entry: [String: Any] = [
            "hooks": [["type": "command", "command": command + state, "timeout": statusHookTimeout]],
        ]
        if let matcher {
            entry["matcher"] = matcher
        }
        return entry
    }

    // does a hook entry already invoke us (idempotency probe)? EITHER path counts: the adapter, which is what
    // a current install writes and what the migration leaves behind, and the generic wrapper, which is what an
    // entry the migration declined to rewrite still names. Accepting only the adapter would answer "not
    // installed" for a customized wrapper entry and add a stock one beside it, so both would fire and the row
    // would be posted twice. Its owner keeps the setup they edited, unguarded by their own choice — the same
    // answer this probe has always given.
    private static func entryUsesWrapper(_ entry: [String: Any], scriptDir: String) -> Bool {
        let probes = [claudeWrapperPath(scriptDir: scriptDir), wrapperPath(scriptDir: scriptDir)]
        guard let commands = entry["hooks"] as? [[String: Any]] else { return false }
        return commands.contains { command in
            guard let command = command["command"] as? String else { return false }
            return probes.contains { command.contains($0) }
        }
    }

    // absent/empty/whitespace-only → fresh empty object; a non-empty file that is not a valid JSON object →
    // throw rather than silently discard the user's file.
    // a wrong-TYPED value is not an absent one: `as?` plus an empty default would read it as missing and then
    // write over it, deleting the key the merge could not understand. Only the events this merge writes
    // are checked; an unrelated event of any shape is never read and round-trips.
    private static func claudeHooksObject(_ root: [String: Any]) throws -> [String: Any] {
        guard let value = root["hooks"] else { return [:] }
        guard let hooks = value as? [String: Any] else { throw MergeError.malformedExistingSettings }
        for hook in claudeHooks where hooks[hook.event] != nil {
            guard hooks[hook.event] is [[String: Any]] else { throw MergeError.malformedExistingSettings }
        }
        return hooks
    }

    private static func parsedObject(_ text: String?) throws -> [String: Any] {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any] else {
            throw MergeError.malformedExistingSettings
        }
        return object
    }

    // serialize a dictionary to pretty-printed, sorted JSON text (deterministic for tests + diffs).
    private static func serialize(_ object: [String: Any], escapingSlashes: Bool = true) -> String {
        var options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys]
        if !escapingSlashes { options.insert(.withoutEscapingSlashes) }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text + "\n"
    }

    // single-quote a string for safe embedding in a /bin/sh command (mirrors CLIInstall.shellQuote).
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // quote a string as a TOML basic (double-quoted) string: escape backslash then double-quote so an
    // arbitrary shell command embeds safely as a config.toml value (the Codex hook `command` field).
    private static func tomlBasicString(_ value: String) -> String {
        "\"" + value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
