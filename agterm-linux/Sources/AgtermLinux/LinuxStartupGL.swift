import CGtk
import Foundation
import Glibc
import agtermCore

/// Resolve the startup renderer before activation can restore windows or start any hooks or panes.
@MainActor enum LinuxStartupGL {
    private static var attempt = LinuxSoftwareRenderingFallback.StartupAttempt()
    private static var pendingNotice = LinuxSoftwareRenderingFallback.isFallbackLaunch(preLaunchProcessEnvironment)

    static func check(unlessForwarding: () -> Bool = { false }) {
        attempt.run(preLaunch: preLaunchProcessEnvironment, check: {
            guard !unlessForwarding() else { return nil }
            return probe()
        }, restart: { failure, environment in
            // Another instance may have registered while this process was probing.
            guard !unlessForwarding() else { return }
            log("agterm: startup desktop OpenGL check failed: \(failure)")
            restart(environment: environment)
        })
    }

    private static func probe() -> String? {
        guard gtk_init_check() != 0, gdk_display_get_default() != nil else { return nil }
        #if DEBUG
        if preLaunchProcessEnvironment["AGTERM_ATSPI_STOP_STARTUP_GL"] == "1" { _ = raise(SIGSTOP) }
        #endif
        let prior = gdk_gl_context_get_current()
        if let prior { g_object_ref(RAW(prior)) }
        let window = OpaquePointer(gtk_window_new())
        let area = makeTerminalGLArea()
        defer {
            gtk_window_destroy(WIN(window))
            if gdk_gl_context_get_current() != prior {
                if let prior { gdk_gl_context_make_current(prior) } else { gdk_gl_context_clear_current() }
            }
            if let prior { g_object_unref(RAW(prior)) }
        }
        gtk_window_set_child(WIN(window), W(area))
        gtk_widget_realize(W(window))
        // The packaged EGL shim retries the config query synchronously during GTK context creation.
        gtk_widget_realize(W(area))
        if LinuxSurfaceFailureInjection.failure(for: .main, environment: preLaunchProcessEnvironment) == .glContext {
            return "injected by AGTERM_ATSPI_SURFACE_FAILURE"
        }
        return checkTerminalGLContext(GLA(area)) { context in
            LinuxSurfaceFailureInjection.startupGLVersion(environment: preLaunchProcessEnvironment)
                ?? readDesktopGLVersion(context)
        }.failure
    }

    private static func restart(environment original: [String: String]) {
        var environment = original
        // GDK takes these out of the live environment in a library constructor. The kernel's
        // initial environment still has them. Restore them only for the replacement image.
        if let handle = FileHandle(forReadingAtPath: "/proc/self/environ") {
            defer { try? handle.close() }
            if let bytes = try? handle.readToEnd() {
                environment = LinuxSoftwareRenderingFallback.restoringActivationTokens(in: original, from: bytes)
            }
        }
        // The real path keeps the packaged preload's $ORIGIN resolving relative to the executable.
        let executable = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
            ?? "/proc/self/exe"
        var argv = CommandLine.arguments.map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else {
            log("agterm: software-rendering restart failed: could not allocate the launch environment")
            return
        }
        argv.append(nil)
        envp.append(nil)
        log(LinuxSoftwareRenderingFallback.relaunchLogLine)
        // Avoid holding inherited pipes, display sockets or other descriptors in the next image.
        guard agterm_mark_extra_fds_cloexec() == 0 else {
            log("agterm: software-rendering restart failed: marking descriptors close-on-exec: \(String(cString: strerror(errno)))")
            return
        }
        execve(executable, argv, envp)
        log("agterm: software-rendering restart failed: \(String(cString: strerror(errno)))")
    }

    static func surfaceRendered(owner: OpaquePointer?, controller: AppController?) {
        guard pendingNotice else { return }
        pendingNotice = false
        let renderer = owner != nil && gdk_gl_context_get_current() == owner
            ? agterm_get_current_gl_renderer().map { String(cString: $0) } : nil
        log("agterm: OpenGL renderer after software-rendering retry: \(renderer ?? "unknown")")
        guard let notice = LinuxSoftwareRenderingFallback.notice(renderer: renderer), let controller else { return }
        // GtkGLArea renders during snapshot. Insert the toast after GTK finishes traversing the widget tree.
        controller.fallbackNoticeCancel = MainTimer.schedule(after: 0) { [weak controller] in
            guard let controller else { return }
            controller.fallbackNoticeCancel = nil
            controller.showToast(notice, timeout: LinuxSoftwareRenderingFallback.noticeTimeout)
        }
    }

    private static func log(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
