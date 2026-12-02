import CGtk
import Foundation
import Testing
import agtermCore
@testable import AgtermLinux

@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGTERM_GTK_TESTS"] == "1"))
struct LinuxSurfaceCreationGTKTests {
    @Test(arguments: [Int32(2), Int32(3)], [false, true])
    func desktopOpenGLVersionGatesCreation(minor: Int32, withBoundCaller: Bool) throws {
        try #require(gtk_init_check() != 0)
        adw_init()
        let session = Session(initialCwd: "/tmp")
        let argv = ["tail", "-f", "server log"]
        session.pendingForegroundCommand = argv
        let store = AppStore(workspaces: [Workspace(name: "Restore", sessions: [session])], paneFinalizer: nil)
        let pane = GhosttySurface(sessionID: session.id, cwd: session.initialCwd,
                                  reportsPaneState: false, usesSessionWatermark: false)
        let resolve: @MainActor (StatusPane) -> LinuxLaunchSeed = { role in
            let capture = session.takePendingForegroundCommand(pane: role)
            return .init(command: nil, initialInput: capture.map(CommandRestore.shellQuotedLine), waitAfterCommand: false)
        }
        pane.launchSeed = .init(environment: [:], backedByZmx: false, shouldPace: false,
                                resolve: resolve, resolveDetached: resolve)
        let window = OpaquePointer(try #require(gtk_window_new()))
        defer { gtk_window_destroy(WIN(window)) }
        gtk_window_set_child(WIN(window), W(pane.rootWidget))
        gtk_widget_realize(W(window))
        pane.realizeWidgetIfNeeded()
        let owner = try #require(gtk_gl_area_get_context(GLA(pane.glArea)))
        gdk_gl_context_clear_current()
        var prior: OpaquePointer?
        defer {
            gdk_gl_context_clear_current()
            if let prior { g_object_unref(RAW(prior)) }
        }
        if withBoundCaller {
            let native = try #require(gtk_widget_get_native(W(window)))
            let windowSurface = try #require(gtk_native_get_surface(native))
            let context = try #require(gdk_surface_create_gl_context(windowSurface, nil))
            prior = context
            try #require(context != owner)
            gdk_gl_context_make_current(context)
        }
        try #require(gdk_gl_context_get_current() == prior)

        var versionReads = 0
        var constructorCalls = 0
        pane.createSurface(app: UnsafeMutableRawPointer(bitPattern: 1), readGLVersion: {
            #expect($0 == owner)
            #expect(gdk_gl_context_get_current() == owner)
            versionReads += 1
            return (4, minor)
        }, construct: { _, _, _, _ in
            constructorCalls += 1
            return nil
        })

        let rejected = minor == 2
        #expect(gdk_gl_context_get_current() == (rejected ? prior : owner))
        #expect(versionReads == 1)
        #expect(constructorCalls == (rejected ? 0 : 1))
        #expect(session.pendingForegroundCommand == (rejected ? argv : nil))
        LinuxForegroundCapture.capture(
            sessions: [session], preserveUnconsumedPending: true,
            panes: { _ in (pane, nil) }, snapshot: { () -> LinuxZmxForegroundResolver.Snapshot? in nil },
            read: { $0.foregroundCommand(zmxSnapshot: $1) })
        #expect(store.snapshot().workspaces.first?.sessions.first?.foregroundCommand == (rejected ? argv : nil))

        // The constructor spy returns nil, so the supported control case gets the generic creation label.
        let label = try #require(gtk_widget_get_next_sibling(W(pane.glArea)))
        #expect(gtk_widget_get_visible(label) != 0)
        let text = String(cString: try #require(gtk_label_get_text(OpaquePointer(label))))
        let failure: LinuxSurfaceFailureKind = rejected ? .glContext : .creation
        #expect(text == LinuxSurfaceFailurePresentation.resolve(failure, role: .main).message)
    }
}
