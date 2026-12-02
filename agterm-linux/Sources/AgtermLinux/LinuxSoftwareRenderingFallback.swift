import Foundation

/// Mesa selects its renderer during driver initialization. Requesting software after a startup GL
/// failure therefore requires a fresh process image and the original launcher environment.
enum LinuxSoftwareRenderingFallback {
    static let softwareKey = "LIBGL_ALWAYS_SOFTWARE"
    /// Set in the relaunched image only; its presence means "this process IS the fallback".
    static let guardKey = "AGTERM_GL_SOFTWARE_FALLBACK"
    /// `AGTERM_DISABLE_GL_FALLBACK=1` keeps the GL-error overlay instead of relaunching.
    static let disableKey = "AGTERM_DISABLE_GL_FALLBACK"

    static let softwareSetting = "To try software rendering, set share/agterm/RENDERER in the installation " +
        "to software, or launch with LIBGL_ALWAYS_SOFTWARE=1."

    static func notice(renderer: String?) -> String {
        let driver = renderer?.split(separator: " ").first?.lowercased()
        let verified = driver.map { ["llvmpipe", "softpipe", "swrast"].contains($0) } ?? false
        let outcome = verified ? "software rendering." : "software rendering requested."
        return "OpenGL failed with the default renderer, so agterm restarted with \(outcome) " + softwareSetting
    }

    /// Mesa's own boolean reading of the variable (`env_var_as_boolean`): only these spellings select
    /// software rendering; empty, `0`, `false` and unknown values leave the hardware driver in charge.
    static func requestsSoftware(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["1", "true", "y", "yes"].contains(value.lowercased())
    }

    static func isFallbackLaunch(_ environment: [String: String]) -> Bool {
        environment[guardKey]?.isEmpty == false
    }

    /// An inherited Wayland connection is consumed by libwayland. The original fd number cannot be
    /// replayed safely, even if WAYLAND_DISPLAY also happens to be set.
    static func relaunchEnvironment(preLaunch environment: [String: String]) -> [String: String]? {
        guard !isFallbackLaunch(environment),
              environment["WAYLAND_SOCKET"] == nil,
              environment[disableKey] != "1",
              !requestsSoftware(environment[softwareKey]) else { return nil }
        var result = environment
        if result[LauncherChildEnvironment.recordMarkerKey]?.isEmpty != false {
            // No launcher record for THIS process (a direct binary or AppImage run). Any AGTERM_ORIG_* keys
            // are stale blanks from an outer pane that restore() would ignore; drop them before writing a
            // record of our own, or the marker would revive them as originals.
            for key in result.keys where key.hasPrefix(LauncherChildEnvironment.originalPrefix) {
                result.removeValue(forKey: key)
            }
            result[LauncherChildEnvironment.recordMarkerKey] = "1"
        }
        record(softwareKey, value: "1", in: &result)
        record(guardKey, value: "1", in: &result)
        return result
    }

    static func restoringActivationTokens(in environment: [String: String], from initial: Data) -> [String: String] {
        var result = environment
        let entries = initial.split(separator: 0)
        for name in ["XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"] {
            let prefix = (name + "=").utf8
            guard let entry = entries.first(where: { $0.starts(with: prefix) }) else { continue }
            result[name] = String(decoding: entry.dropFirst(prefix.count), as: UTF8.self)
        }
        return result
    }

    /// `agterm_set` from the launcher: keep the caller's value as `AGTERM_ORIG_<NAME>`, or list the name as
    /// unset, then assign.
    private static func record(_ name: String, value: String, in environment: inout [String: String]) {
        let unsetKey = LauncherChildEnvironment.unsetListKey
        if let original = environment[name] {
            environment[LauncherChildEnvironment.originalPrefix + name] = original
        } else {
            let listed = environment[unsetKey] ?? ""
            environment[unsetKey] = listed.isEmpty ? name : "\(listed) \(name)"
        }
        environment[name] = value
    }

    /// The stderr line written just before the relaunch.
    static let relaunchLogLine =
        "agterm: GL context failed with the default renderer; restarting once with LIBGL_ALWAYS_SOFTWARE=1"

    struct StartupAttempt {
        private var checked = false

        mutating func run(preLaunch: [String: String], check: () -> String?,
                          restart: (String, [String: String]) -> Void) {
            guard !checked, let target = relaunchEnvironment(preLaunch: preLaunch) else { return }
            checked = true
            if let failure = check() { restart(failure, target) }
        }
    }
}

/// The live process environment read by `main()` before its first `setenv`. GDK's library
/// constructor may already have removed the startup activation tokens.
let preLaunchProcessEnvironment = ProcessInfo.processInfo.environment
