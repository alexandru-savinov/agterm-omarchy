import CGtk
import Foundation
import Testing
@testable import AgtermLinux

@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGTERM_GTK_TESTS"] == "1"))
struct IconFallbackGTKTests {
    @Test func missingThemeResolvesBundledSVGs() throws {
        try #require(gtk_init_check() != 0)
        let theme = try #require(gtk_icon_theme_new())
        defer { g_object_unref(RAW(theme)) }

        // Give the test its own theme and exclude host icons and GTK's built-in icon files.
        // GTK still supplies the hicolor index, including its scalable/actions directory.
        gtk_icon_theme_set_search_path(theme, [nil])
        gtk_icon_theme_set_resource_path(theme, [nil])
        gtk_icon_theme_set_theme_name(theme, "agterm-test-uninstalled-theme")
        try #require(gtk_icon_theme_has_icon(theme, "utilities-terminal-symbolic") == 0)
        installAppIcons(in: theme)

        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let fallbackIcons = [
            "application-x-addon", "applications-graphics", "folder-open", "go-down", "go-up", "input-keyboard",
            "preferences-desktop-display", "preferences-system-notifications", "preferences-system", "starred",
            "utilities-terminal", "view-restore", "web-browser",
        ]
        let appIcons = [
            "agterm-flag", "agterm-grid", "agterm-new-session", "agterm-new-workspace", "agterm-quick",
            "agterm-remote-disconnected", "agterm-remote", "agterm-scratch-fill", "agterm-scratch", "agterm-sidebar",
            "agterm-split-fill", "agterm-split",
        ]
        for (directory, icons) in [("icon-fallbacks", fallbackIcons), ("icons", appIcons)] {
            for icon in icons {
                let name = "\(icon)-symbolic"
                let expected = resources.appendingPathComponent("\(directory)/hicolor/scalable/actions/\(name).svg")
                #expect(iconPath(name, in: theme) == expected.resolvingSymlinksInPath().path, "\(name)")
            }
        }
    }

    private func iconPath(_ name: String, in theme: OpaquePointer) -> String? {
        guard gtk_icon_theme_has_icon(theme, name) != 0,
              let icon = gtk_icon_theme_lookup_icon(theme, name, nil, 16, 1, GTK_TEXT_DIR_NONE, GtkIconLookupFlags(rawValue: 0))
        else { return nil }
        defer { g_object_unref(RAW(icon)) }
        guard let file = gtk_icon_paintable_get_file(icon) else { return nil }
        defer { g_object_unref(RAW(file)) }
        guard let path = g_file_get_path(file) else { return nil }
        defer { g_free(path) }
        return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path
    }
}
