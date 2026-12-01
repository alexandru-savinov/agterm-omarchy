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
    var activationConflict: String?
}

public extension IntegrationService {
    var openCodeConfigurationDirectory: URL? { resolveOpenCode().configurationDirectory }

    func detectedOpenCodeVersion() -> AgentHooksInstall.OpenCode.Version? { resolveOpenCode().version }

    var needsOpenCodeVersionChoice: Bool {
        guard !skipOpenCode else { return false }
        let detection = resolveOpenCode()
        guard detection.version == nil else { return false }
        let legacy = environment.homeDirectory.appendingPathComponent(".config/opencode")
        return [legacy, detection.configurationDirectory].compactMap { $0 }
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }
}

extension IntegrationService {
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

    private func openCodeDirectory(override: String?) -> URL? {
        AgentHooksInstall.OpenCode.configurationDirectory(
            home: environment.homeDirectory.path, opencodeConfigDirectory: override,
            xdgConfigHome: environment.xdgConfigHome, workingDirectory: FileManager.default.currentDirectoryPath
        ).map { URL(fileURLWithPath: $0) }
    }

    private func resolveOpenCodeActivation(probeVersion: Bool) -> OpenCodeDetection {
        let base = openCodeActivationDirectory
        let executable = environment.agentExecutable(.opencode)
        var detection = OpenCodeDetection(version: nil, configurationDirectory: base,
                                          executableFound: executable != nil, versionProbeDeferred: !probeVersion)
        if probeVersion, let executable, let output = openCodeVersionOutput(executable),
           let major = AgentHooksInstall.OpenCode.majorVersion(in: output) {
            detection.version = AgentHooksInstall.OpenCode.Version(rawValue: "v" + major)
            if detection.version == nil {
                detection.unsupportedMajor = major
                return detection
            }
        } else {
            detection.version = openCodeVersion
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
                detection.activationConflict = "OpenCode has both the global and override copies of the managed v1 plugin. "
                    + "Run agtermctl integration uninstall hooks --only opencode, then install again."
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

    private func openCodeVersionOutput(_ executable: URL) -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--version"]
        var childEnvironment = environment.probeEnvironment.filter { !$0.key.hasPrefix("AGTERM_") }
        childEnvironment["PATH"] = (environment.pathDirectories + [environment.userBinDirectory])
            .map(\.path).joined(separator: ":") + ":/usr/local/bin:/usr/bin:/bin"
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        guard finishOpenCodeProbe(process) else { return nil }
        // A descendant may have inherited stdout. Read only data already in the pipe.
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return nil }
        return String(bytes: buffer.prefix(count), encoding: .utf8)
    }

    private func finishOpenCodeProbe(_ process: Process) -> Bool {
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return false }
        if ended.wait(timeout: .now() + 3) == .timedOut {
            if process.isRunning { process.terminate() }
            if ended.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            return false
        }
        return process.terminationStatus == 0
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
        let succeeded = finishOpenCodeProbe(process)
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
