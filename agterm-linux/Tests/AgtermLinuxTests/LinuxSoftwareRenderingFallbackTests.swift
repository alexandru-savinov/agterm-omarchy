import Testing
@testable import AgtermLinux

@Suite("Software-rendering fallback")
struct LinuxSoftwareRenderingFallbackTests {
    typealias Fallback = LinuxSoftwareRenderingFallback

    @Test("reads LIBGL_ALWAYS_SOFTWARE the way Mesa does")
    func mesaBoolean() {
        for value in ["1", "true", "TRUE", "y", "yes"] { #expect(Fallback.requestsSoftware(value)) }
        for value in [nil, "", "0", "false", "no", "maybe"] { #expect(!Fallback.requestsSoftware(value)) }
    }

    @Test("relaunches a default-renderer launch with software rendering and the guard")
    func relaunchesDefaultLaunch() throws {
        let env = try #require(Fallback.relaunchEnvironment(preLaunch: ["PATH": "/usr/bin"]))
        #expect(env["LIBGL_ALWAYS_SOFTWARE"] == "1")
        #expect(Fallback.isFallbackLaunch(env))
        #expect(env["PATH"] == "/usr/bin")
    }

    @Test("declines when already retried, disabled, using software, or using an inherited Wayland socket",
          arguments: [
              ["AGTERM_GL_SOFTWARE_FALLBACK": "1"],
              ["AGTERM_DISABLE_GL_FALLBACK": "1"],
              ["LIBGL_ALWAYS_SOFTWARE": "1"],
              ["LIBGL_ALWAYS_SOFTWARE": "true"],
              ["WAYLAND_SOCKET": "3", "WAYLAND_DISPLAY": "wayland-0"],
              ["WAYLAND_SOCKET": ""],
          ])
    func declines(environment: [String: String]) {
        #expect(Fallback.relaunchEnvironment(preLaunch: environment) == nil)
    }

    @Test("a relaunched image never relaunches again")
    func relaunchedImageDeclines() throws {
        let first = try #require(Fallback.relaunchEnvironment(preLaunch: ["WAYLAND_DISPLAY": "wayland-0"]))
        #expect(first["WAYLAND_DISPLAY"] == "wayland-0")
        #expect(Fallback.relaunchEnvironment(preLaunch: first) == nil)
        var softwareStripped = first
        softwareStripped["LIBGL_ALWAYS_SOFTWARE"] = "0"
        #expect(Fallback.relaunchEnvironment(preLaunch: softwareStripped) == nil)
    }

    @Test("children of the relaunched image see neither variable when the caller had none")
    func childrenWithoutLauncherRecord() throws {
        let stale = ["AGTERM_ORIG_LD_LIBRARY_PATH": "", "AGTERM_ORIG_UNSET": "", "LD_LIBRARY_PATH": "/opt/lib"]
        let env = try #require(Fallback.relaunchEnvironment(preLaunch: stale))
        let child = LauncherChildEnvironment.sanitized(env)
        #expect(child["LIBGL_ALWAYS_SOFTWARE"] == nil)
        #expect(child["AGTERM_GL_SOFTWARE_FALLBACK"] == nil)
        #expect(child["LD_LIBRARY_PATH"] == "/opt/lib")
        #expect(!child.keys.contains { $0.hasPrefix("AGTERM_ORIG_") })
    }

    @Test("appends to the packaged launcher's record and restores the caller's own value")
    func childrenWithLauncherRecord() throws {
        let launched = [
            "AGTERM_ORIG_SET": "1",
            "AGTERM_ORIG_UNSET": "AGTERM_ZMX_PATH",
            "AGTERM_ORIG_LD_LIBRARY_PATH": "/caller/lib",
            "LD_LIBRARY_PATH": "/bundle/lib:/caller/lib",
            "AGTERM_ZMX_PATH": "/bundle/bin/zmx",
            "LIBGL_ALWAYS_SOFTWARE": "0",
        ]
        let env = try #require(Fallback.relaunchEnvironment(preLaunch: launched))
        #expect(env["AGTERM_ORIG_UNSET"] == "AGTERM_ZMX_PATH AGTERM_GL_SOFTWARE_FALLBACK")
        let child = LauncherChildEnvironment.sanitized(env)
        #expect(child["LIBGL_ALWAYS_SOFTWARE"] == "0")
        #expect(child["AGTERM_GL_SOFTWARE_FALLBACK"] == nil)
        #expect(child["AGTERM_ZMX_PATH"] == nil)
        #expect(child["LD_LIBRARY_PATH"] == "/caller/lib")
    }

    @Test("the hardware-only GL injection fails only off software rendering")
    func hardwareInjection() {
        let hardware = ["AGTERM_ATSPI_SCENARIO": "gl-fallback", "AGTERM_ATSPI_SURFACE_FAILURE": "gl-context-hardware:main"]
        var software = hardware
        software["LIBGL_ALWAYS_SOFTWARE"] = "1"
        #if DEBUG
        #expect(LinuxSurfaceFailureInjection.failure(for: .main, environment: hardware) == .glContext)
        #endif
        #expect(LinuxSurfaceFailureInjection.failure(for: .main, environment: software) == nil)
        #expect(LinuxSurfaceFailureInjection.failure(for: .split, environment: hardware) == nil)
    }

    @Test(arguments: [nil, "", "NVIDIA RTX A4000", "Mesa Intel(R) Arc(TM)"])
    func unverifiedRendererDoesNotProduceANotice(renderer: String?) {
        #expect(Fallback.notice(renderer: renderer) == nil)
    }

    @Test(arguments: ["llvmpipe (LLVM 21.1.8, 256 bits)", "softpipe", "swrast"])
    func verifiedNoticeDescribesTheActiveRenderer(renderer: String) {
        #expect(Fallback.notice(renderer: renderer)?.contains("restarted with software rendering.") == true)
    }

    @Test("the fallback notice uses a 20-second timeout")
    func noticeTimeout() {
        #expect(Fallback.noticeTimeout == 20)
    }

    @Test func glFailureExplainsThePackagedSoftwareSetting() {
        let presentation = LinuxSurfaceFailurePresentation.resolve(.glContext, role: .main)
        #expect(presentation.message.contains("share/agterm/RENDERER"))
        #expect(presentation.message.contains("software"))
    }

    @Test(arguments: [nil, "OpenGL 4.3 is required (4.2 available)", "GtkGLArea has no GL context",
                      "GtkGLArea's GL context is not current"])
    func onlyFailedStartupChecksCanRequestOneExec(failure: String?) {
        // A successful check (including one rescued by the EGL shim) ends the startup decision.
        // A restart closure that returns models a failed exec, which also consumes the attempt.
        var attempt = Fallback.StartupAttempt()
        var probes = 0
        var reasons: [String] = []
        for _ in 0..<2 {
            attempt.run(preLaunch: [:], check: {
                probes += 1
                return failure
            }, restart: { reason, environment in
                reasons.append(reason)
                #expect(environment[Fallback.softwareKey] == "1")
            })
        }
        #expect(probes == 1)
        #expect(reasons == [failure].compactMap { $0 })
    }
}
