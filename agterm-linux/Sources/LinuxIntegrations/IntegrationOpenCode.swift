import Foundation
import agtermCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct OpenCodeDetection {
    var version: AgentHooksInstall.OpenCode.Version?
    var configurationDirectory: URL?
    var executableFound = false
    var unsupportedMajor: String?
    var versionProbeDeferred = false
    var activationProbeFailure: String?
    var activationConflict: String?
}

public extension IntegrationService {
    var openCodeConfigurationDirectory: URL? { resolveOpenCode().configurationDirectory }

    func detectedOpenCodeVersion() -> AgentHooksInstall.OpenCode.Version? { resolveOpenCode().version }

    var needsOpenCodeVersionChoice: Bool {
        guard !skipsOpenCodeInstallation else { return false }
        let detection = resolveOpenCode()
        guard detection.version == nil else { return false }
        let legacy = environment.homeDirectory.appendingPathComponent(".config/opencode")
        return [legacy, detection.configurationDirectory].compactMap { $0 }
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Plan a change to agterm's per-user OpenCode hook preference.
    func planOpenCodePreference(skip: Bool) throws -> IntegrationPlan {
        guard geteuid() != 0 else {
            return IntegrationPlan(kind: .hooks, steps: [],
                                   conflicts: ["Run agent hook setup as the desktop user."], operations: [])
        }
        let path = openCodePreferencePath
        let target = IntegrationFilesystem.resolvedWriteTarget(path)
        let exists = openCodeOptedOut
        let contents = "skip\n"
        if exists {
            guard IntegrationFilesystem.itemType(path) == .typeRegular,
                  (try? String(contentsOf: path, encoding: .utf8)) == contents else {
                return IntegrationPlan(kind: .hooks, steps: [],
                                       conflicts: ["The OpenCode hook preference at \(path.path) is unrecognized."], operations: [])
            }
        }
        guard skip != exists else { return IntegrationPlan(kind: .hooks, steps: [], operations: []) }
        try checkHookFile(path: path, target: target)
        var steps: [IntegrationPlanStep] = []
        var operations: [IntegrationOperation] = []
        if skip {
            steps.append(IntegrationPlanStep(action: "Write", path: path.path, detail: Self.openCodeOptOutDetail))
            operations.append(.writeText(path: path.path, target: target.path, contents: contents, backup: false,
                                         expectedPath: .missing, expectedTarget: .missing, expectedBackup: nil, protectedWrite: true))
        } else {
            let backup = try hookBackup(path: target, exists: true, steps: &steps,
                                        detail: "Save the OpenCode hook preference.")
            steps.append(IntegrationPlanStep(action: "Remove", path: path.path, detail: "Allow future OpenCode hook installs."))
            let expected = IntegrationFilesystem.fingerprint(path, contents: Data(contents.utf8))
            operations.append(.removeFile(path: path.path, target: target.path, expected: expected, expectedBackup: backup))
        }
        return IntegrationPlan(kind: .hooks, steps: steps, operations: operations)
    }
}

extension IntegrationService {
    static let openCodeOptOutDetail = "OpenCode hook installation is opted out. "
        + "Run agtermctl integration opencode enable to allow it again."
    static let duplicateOpenCodeV1Detail = "OpenCode has both the global and override copies of the managed v1 plugin. "
        + "Run agtermctl integration uninstall hooks --only opencode, then install again."
    static let openCodeSkipHint = "Use --opencode-version skip to opt out of OpenCode hook installation."

    var openCodePreferencePath: URL { environment.homeDirectory.appendingPathComponent(".config/agterm/opencode-hooks") }
    var openCodeOptedOut: Bool { IntegrationFilesystem.itemType(openCodePreferencePath) != nil }
    var skipsOpenCodeInstallation: Bool { skipOpenCode || openCodeOptedOut }

    func resolveOpenCode(forActivation: Bool = false, probeVersion: Bool = true) -> OpenCodeDetection {
        if forActivation { return resolveOpenCodeActivation(probeVersion: probeVersion) }
        let legacy = environment.homeDirectory.appendingPathComponent(".config/opencode")
        if openCodeVersion == .v1 { return OpenCodeDetection(version: .v1, configurationDirectory: legacy) }
        let probe = probeOpenCode()
        let fallback = AgentHooksInstall.OpenCode.configurationDirectory(
            home: environment.homeDirectory.path, opencodeConfigDirectory: environment.openCodeConfigDirectory,
            xdgConfigHome: environment.xdgConfigHome, workingDirectory: FileManager.default.currentDirectoryPath)
            .map { URL(fileURLWithPath: $0) }
        let v2Directory = probe?.configurationDirectory ?? (probe == nil ? fallback : nil)
        var version = openCodeVersion ?? probe?.version
        if version == nil {
            // An existing managed entrypoint proves its loader when the CLI is unavailable.
            for major in AgentHooksInstall.OpenCode.Version.allCases {
                guard let base = major == .v1 ? legacy : v2Directory else { continue }
                let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: base.path, version: major)
                if let text = try? String(contentsOfFile: path, encoding: .utf8),
                   text.contains(AgentHooksInstall.OpenCode.marker(version: major)) { version = major; break }
            }
        }
        return OpenCodeDetection(
            version: version, configurationDirectory: version == .v1 ? legacy : v2Directory,
            executableFound: probe?.executableFound == true || environment.hasAgentExecutable(.opencode)
        )
    }

    var globalOpenCodeDirectory: URL? {
        openCodeDirectory(override: nil)
    }

    var openCodeActivationDirectory: URL? {
        let override = environment.openCodeConfigDirectory.flatMap { $0.isEmpty ? nil : $0 }
        return openCodeDirectory(override: override)
    }

    func openCodeActivationPluginPaths() -> [(path: URL, version: AgentHooksInstall.OpenCode.Version)] {
        guard let base = openCodeActivationDirectory else { return [] }
        var entries = AgentHooksInstall.OpenCode.Version.allCases.map { (base, $0) }
        // V1 loads the global directory even if OPENCODE_CONFIG_DIR is set.
        if let global = globalOpenCodeDirectory, global.path != base.path {
            entries.append((global, .v1))
        }
        return entries.map { directory, version in
            let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: directory.path, version: version)
            return (URL(fileURLWithPath: path), version)
        }
    }

    private func openCodeDirectory(override: String?) -> URL? {
        AgentHooksInstall.OpenCode.configurationDirectory(
            home: environment.homeDirectory.path, opencodeConfigDirectory: override,
            xdgConfigHome: environment.xdgConfigHome, workingDirectory: FileManager.default.currentDirectoryPath
        ).map { URL(fileURLWithPath: $0) }
    }

    private func resolveOpenCodeActivation(probeVersion: Bool) -> OpenCodeDetection {
        let base = openCodeActivationDirectory
        let executable = environment.agentExecutable(.opencode)
        var detection = OpenCodeDetection(version: openCodeVersion, configurationDirectory: base,
                                          executableFound: executable != nil, versionProbeDeferred: !probeVersion)
        if probeVersion, let executable {
            let probe = activationOpenCodeVersion(executable)
            detection.activationProbeFailure = probe.failure
            if let major = probe.major {
                detection.version = AgentHooksInstall.OpenCode.Version(rawValue: "v" + major)
                if detection.version == nil {
                    detection.unsupportedMajor = major
                    return detection
                }
            }
        }

        let directories = [base, globalOpenCodeDirectory].compactMap { $0 }
        var seenPlugins: Set<String> = []
        let entries = directories.flatMap { directory in
            managedOpenCodeVersions(in: directory).map { (directory: directory, version: $0) }
        }.filter { entry in
            let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: entry.directory.path, version: entry.version)
            return seenPlugins.insert(IntegrationFilesystem.resolvedWriteTarget(URL(fileURLWithPath: path)).path).inserted
        }
        if detection.version == nil {
            let versions = Set(entries.map(\.version))
            if versions.count == 1 {
                detection.version = versions.first
            } else if versions.count > 1, Set(entries.map(\.directory)).count > 1 {
                detection.activationConflict = "OpenCode's global and override directories contain different managed plugin "
                    + "versions. Rerun and choose --opencode-version v1 or v2, or use --opencode-version skip."
            }
        }
        if detection.version == .v1 {
            let v1 = entries.filter { $0.version == .v1 }
            if v1.count > 1 {
                detection.activationConflict = Self.duplicateOpenCodeV1Detail
            } else if let existing = v1.first {
                detection.configurationDirectory = existing.directory
            }
        }

        return detection
    }

    private func managedOpenCodeVersions(in directory: URL) -> [AgentHooksInstall.OpenCode.Version] {
        AgentHooksInstall.OpenCode.Version.allCases.filter { version in
            let path = AgentHooksInstall.OpenCode.pluginPath(configurationDirectory: directory.path, version: version)
            guard IntegrationFilesystem.itemType(URL(fileURLWithPath: path)) == .typeRegular,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return text.firstHookLine == AgentHooksInstall.OpenCode.marker(version: version)
        }
    }

    private func activationOpenCodeVersion(_ executable: URL) -> (major: String?, failure: String?) {
        let resolved = executable.resolvingSymlinksInPath()
        let binary: URL
        if resolved.lastPathComponent == "mise" {
            // Running the shim itself can install a lazy tool. Look up an existing binary first.
            let lookup = activationOpenCodeProbe(resolved, arguments: ["which", "opencode"])
            let command = "opencode --version was skipped because mise which opencode"
            if let failure = lookup.failure {
                let reason: OpenCodeProbeFailure.Reason = lookup.miseReportsMissingTool ? .notInstalled : failure.reason
                return (nil, "\(reason.rawValue). \(command) \(failure.detail).\(lookup.stderrDetail)")
            }
            let path = lookup.output.trimmingCharacters(in: .whitespacesAndNewlines)
            binary = URL(fileURLWithPath: path)
            let target = binary.resolvingSymlinksInPath()
            guard path.hasPrefix("/"), target != resolved,
                  IntegrationFilesystem.itemType(target) == .typeRegular,
                  FileManager.default.isExecutableFile(atPath: target.path) else {
                return (nil, "not installed. \(command) did not return an installed executable (exit status 0).\(lookup.stderrDetail)")
            }
        } else {
            binary = executable
        }
        let probe = activationOpenCodeProbe(binary, arguments: ["--version"])
        if let failure = probe.failure {
            return (nil, "\(failure.reason.rawValue). opencode --version \(failure.detail).\(probe.stderrDetail)")
        }
        guard let major = AgentHooksInstall.OpenCode.majorVersion(in: probe.output) else {
            return (nil, "unparseable version output. opencode --version did not print a version (exit status 0).\(probe.stderrDetail)")
        }
        return (major, nil)
    }

    private func activationOpenCodeProbe(_ executable: URL, arguments: [String]) -> OpenCodeProbeOutput {
        guard let output = Self.openCodeCaptureFile(), let stderr = Self.openCodeCaptureFile() else {
            return OpenCodeProbeOutput(output: "", stderr: "",
                                       failure: OpenCodeProbeFailure(reason: .launch, detail: "could not capture its output"))
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var childEnvironment = environment.probeEnvironment.filter { !$0.key.hasPrefix("AGTERM_") }
        childEnvironment["PATH"] = (environment.pathDirectories + [environment.userBinDirectory])
            .map(\.path).joined(separator: ":") + ":/usr/local/bin:/usr/bin:/bin"
        childEnvironment["MISE_AUTO_INSTALL"] = "false"
        childEnvironment["MISE_NOT_FOUND_AUTO_INSTALL"] = "false"
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = stderr
        let failure = finishOpenCodeProbe(process)
        return OpenCodeProbeOutput(output: Self.readOpenCodeCapture(output, limit: 4096),
                                   stderr: Self.readOpenCodeCapture(stderr, limit: 1024), failure: failure)
    }

    // Anonymous capture files keep full pipes from blocking the probe and inherited descriptors from delaying reads.
    private static func openCodeCaptureFile() -> FileHandle? {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("agterm-opencode-XXXXXX")
        var path = Array(template.path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { return nil }
        guard unlink(path) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func readOpenCodeCapture(_ handle: FileHandle, limit: Int) -> String {
        var buffer = [UInt8](repeating: 0, count: limit)
        let count = pread(handle.fileDescriptor, &buffer, limit, 0)
        return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
    }

    private func finishOpenCodeProbe(_ process: Process) -> OpenCodeProbeFailure? {
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch {
            return OpenCodeProbeFailure(reason: .launch, detail: "could not start (\(error.localizedDescription))")
        }
        if ended.wait(timeout: .now() + 3) == .timedOut {
            if process.isRunning { process.terminate() }
            if ended.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            return OpenCodeProbeFailure(reason: .timeout, detail: "timed out after 3 seconds")
        }
        if process.terminationReason == .uncaughtSignal {
            return OpenCodeProbeFailure(reason: .failed, detail: "was terminated by signal \(process.terminationStatus)")
        }
        guard process.terminationStatus != 0 else { return nil }
        return OpenCodeProbeFailure(reason: .failed, detail: "failed (exit status \(process.terminationStatus))")
    }

    private func probeOpenCode() -> OpenCodeDetection? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agterm-opencode-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: file) else { return nil }
        defer { try? handle.close(); try? FileManager.default.removeItem(at: file) }
        var childEnvironment = environment.probeEnvironment.filter { !$0.key.hasPrefix("AGTERM_") }
        childEnvironment["PATH"] = (environment.pathDirectories + [environment.userBinDirectory])
            .map(\.path).joined(separator: ":") + ":/usr/local/bin:/usr/bin:/bin"
        if let value = environment.openCodeConfigDirectory { childEnvironment["OPENCODE_CONFIG_DIR"] = value }
        if let value = environment.xdgConfigHome { childEnvironment["XDG_CONFIG_HOME"] = value }
        let marker = "agterm-opencode-\(UUID().uuidString)"
        // The POSIX hop reads exported values even when the login shell is fish.
        let command = "/usr/bin/printf '\\n\(marker)\\n%s\\000%s\\000%s\\000%s\\000%s\\000%s\\000' "
            + "\"$HOME\" \"$PWD\" \"${OPENCODE_CONFIG_DIR+x}\" \"${OPENCODE_CONFIG_DIR-}\" \"${XDG_CONFIG_HOME-}\" "
            + "\"$(command -v opencode)\"; "
            + "exec /usr/bin/env opencode --version"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: childEnvironment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh")
        process.arguments = ["-ilc", "exec /bin/sh -c " + CommandRestore.shellQuotedLine([command])]
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        let succeeded = finishOpenCodeProbe(process) == nil
        guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? input.close() }
        guard let data = try? input.read(upToCount: 65_536) else { return nil }
        let output = String(decoding: data, as: UTF8.self)
        guard let boundary = output.range(of: "\n\(marker)\n") else { return nil }
        let fields = output[boundary.upperBound...].split(separator: "\0", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 7 else { return nil }
        let path = AgentHooksInstall.OpenCode.configurationDirectory(
            home: fields[0], opencodeConfigDirectory: fields[2].isEmpty ? nil : fields[3],
            xdgConfigHome: fields[4], workingDirectory: fields[1])
        return OpenCodeDetection(
            version: succeeded ? AgentHooksInstall.OpenCode.Version(versionOutput: fields[6]) : nil,
            configurationDirectory: path.map { URL(fileURLWithPath: $0) }, executableFound: !fields[5].isEmpty)
    }
}

private struct OpenCodeProbeOutput {
    let output: String
    let stderr: String
    let failure: OpenCodeProbeFailure?

    var miseReportsMissingTool: Bool {
        guard failure?.reason == .failed else { return false }
        return stderr.split(separator: "\n").contains { line in
            line.contains("opencode") && (
                line.contains("not installed") || line.contains("not currently active") || line.contains("not a mise bin")
            )
        }
    }

    var stderrDetail: String {
        let singleLine = stderr.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let printable = singleLine.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let excerpt = String(String.UnicodeScalarView(printable.prefix(240)))
        guard !excerpt.isEmpty else { return " No stderr output." }
        let suffix = printable.count > 240 ? "…" : ""
        return " Stderr reported “\(excerpt)\(suffix)”."
    }
}

private struct OpenCodeProbeFailure {
    enum Reason: String {
        case launch = "version probe could not launch"
        case timeout = "version probe timed out"
        case failed = "version probe failed"
        case notInstalled = "not installed"
    }

    let reason: Reason
    let detail: String
}
