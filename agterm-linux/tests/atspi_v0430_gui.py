"""User-driven v0.42/v0.43 acceptance against real GTK and WebKit widgets."""

import ctypes
import ctypes.util
import os
from pathlib import Path
import subprocess
import shlex
import time

from atspi_smoke import (Atspi, activate, collect, describe_tree, launch, mouse_click,
                         mouse_drag, press_x11_key, raw_control_json, right_click,
                         sidebar_session_row, sidebar_session_row_label, stop, type_x11_text, wait_for)


def wait_for_stable_row(session_row):
    previous = None

    def row_settled():
        nonlocal previous
        current = None
        try:
            row = session_row()
            component = row.get_component_iface() if row else None
            if component:
                bounds = component.get_extents(Atspi.CoordType.WINDOW)
                if bounds.width > 0 and bounds.height > 0:
                    current = (bounds.x, bounds.y, bounds.width, bounds.height)
        except Exception:
            pass  # A row replaced during layout can disappear between lookup and sampling.
        settled = current is not None and current == previous
        previous = current
        return settled

    wait_for(row_settled, "companion row did not settle before opening its context menu")


class _XWindowAttributes(ctypes.Structure):
    _fields_ = [("x", ctypes.c_int), ("y", ctypes.c_int), ("width", ctypes.c_int), ("height", ctypes.c_int),
                ("border_width", ctypes.c_int), ("depth", ctypes.c_int), ("visual", ctypes.c_void_p),
                ("root", ctypes.c_ulong), ("class_", ctypes.c_int), ("bit_gravity", ctypes.c_int),
                ("win_gravity", ctypes.c_int), ("backing_store", ctypes.c_int), ("backing_planes", ctypes.c_ulong),
                ("backing_pixel", ctypes.c_ulong), ("save_under", ctypes.c_int), ("colormap", ctypes.c_ulong),
                ("map_installed", ctypes.c_int), ("map_state", ctypes.c_int), ("all_event_masks", ctypes.c_long),
                ("your_event_mask", ctypes.c_long), ("do_not_propagate_mask", ctypes.c_long),
                ("override_redirect", ctypes.c_int), ("screen", ctypes.c_void_p)]


_X11 = {}


def override_redirect_windows_at(x, y):
    """Mapped override-redirect top-level X windows (tooltips, popups) whose rectangle holds the root point.

    A press there never reaches the main window. Read through libX11 because the CI image has no x11-utils.
    """
    if not _X11:
        lib = ctypes.cdll.LoadLibrary(ctypes.util.find_library("X11") or "libX11.so.6")
        lib.XOpenDisplay.restype = ctypes.c_void_p
        lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
        lib.XDefaultRootWindow.restype = ctypes.c_ulong
        lib.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
        lib.XQueryTree.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
                                   ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.POINTER(ctypes.c_ulong)),
                                   ctypes.POINTER(ctypes.c_uint)]
        lib.XGetWindowAttributes.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(_XWindowAttributes)]
        lib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
        lib.XFree.argtypes = [ctypes.c_void_p]
        # Xlib's default handler exits the process when a listed window is destroyed before it is read.
        handler_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)
        lib.XSetErrorHandler.argtypes = [handler_type]
        lib.XSetErrorHandler.restype = ctypes.c_void_p
        handler = handler_type(lambda display, event: 0)
        lib.XSetErrorHandler(handler)
        display = lib.XOpenDisplay(None)
        assert display, "XOpenDisplay failed"
        _X11.update(lib=lib, display=display, root=lib.XDefaultRootWindow(display), handler=handler)
    lib, display = _X11["lib"], _X11["display"]
    root, parent, children, count = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.POINTER(ctypes.c_ulong)(), ctypes.c_uint()
    lib.XSync(display, 0)
    # Fail closed: an unread window tree must never read as "nothing covers the point".
    assert lib.XQueryTree(display, _X11["root"], ctypes.byref(root), ctypes.byref(parent), ctypes.byref(children),
                          ctypes.byref(count)), "XQueryTree failed; the windows over the press point are unknown"
    windows = [children[index] for index in range(count.value)]
    if children:
        lib.XFree(children)
    found = []
    for window in windows:
        attributes = _XWindowAttributes()
        if (lib.XGetWindowAttributes(display, window, ctypes.byref(attributes)) and attributes.override_redirect
                and attributes.map_state == 2  # IsViewable
                and attributes.x <= x < attributes.x + attributes.width
                and attributes.y <= y < attributes.y + attributes.height):
            found.append(f"{window}:{attributes.width}x{attributes.height}+{attributes.x}+{attributes.y}")
    return found


def verify_v0430_gui(env, state):
    process, app = launch(env)

    def request(command, target=None, args=None):
        reply = raw_control_json(env, {"cmd": command, "target": target, "args": args or {}})
        assert reply["ok"], reply
        return reply.get("result", {})

    def row(identity):
        return next(item for workspace in request("tree")["tree"]["workspaces"]
                    for item in workspace["sessions"] if item["id"] == identity)

    def text():
        return next(iter(row(identity).get("htmlOverlays", [])), {}).get("text", {})

    def button(name, *, required=True):
        roles = ("push button", "toggle button", "button", "menu item")
        return wait_for(lambda: next((item for item in collect(app, name=name) if item.get_role_name() in roles), None),
                        "missing real GUI button: " + name, required=required)

    def rendered_text():
        pieces = []
        for node in collect(app):
            try:
                interface = node.get_text_iface()
                if interface:
                    pieces.append(Atspi.Text.get_text(node, 0, Atspi.Text.get_character_count(node)))
            except Exception:
                pass
        return "\n".join(pieces)

    def capture(name):
        if artifacts := os.environ.get("AGTERM_UI_ARTIFACT_DIR"):
            from x11_capture import capture
            capture(str(Path(artifacts, name + ".png")))

    try:
        marker = Path(state, "gui-program.pid")
        command = "/bin/sh -c " + shlex.quote("echo $$ > " + shlex.quote(str(marker)) + "; exec sleep 3600")
        identity = request("session.new", args={"name": "GUI acceptance", "command": command})["id"]
        wait_for(marker.exists, "GUI fixture program did not start")
        pid = int(marker.read_text())
        source = Path(state, "gui-records.jsonl")
        source.write_text('{"nested":{"message":"needle","array":[1,2,3]}}\n{"nested":{"message":"other"}}\n')
        request("session.overlay.open", identity, {"textFile": str(source)})
        activate(button("Expand: off"))
        wait_for(lambda: text().get("expand"), "GUI Expand did not update the JSONL page")
        wait_for(lambda: '"array"' in rendered_text(), "expanded JSONL records did not render in the real document")
        capture("jsonl-expanded")
        activate(button("Expand: on"))
        wait_for(lambda: not text().get("expand"), "GUI collapse did not update the JSONL page")
        expected_wrap = not bool(text().get("wrap"))
        activate(button("Wrap: off" if expected_wrap else "Wrap: on"))
        wait_for(lambda: bool(text().get("wrap")) == expected_wrap, "GUI Wrap did not change the page")
        press_x11_key("ctrl+f", process.pid)
        type_x11_text("needle", process.pid)
        wait_for(lambda: text().get("search", {}).get("query") == "needle", "GUI find did not own the keyboard")
        request("theme.set", args={"name": "Catppuccin Latte"})
        wait_for(lambda: text().get("search", {}).get("matches") == 1, "theme rebuild lost search results")
        type_x11_text("X", process.pid)
        wait_for(lambda: text().get("search", {}).get("query") == "needleX", "theme rebuild lost the find caret/focus")
        assert bool(text().get("wrap")) == expected_wrap, text()
        request("session.overlay.close", identity)

        diff = Path(state, "gui-files.diff")
        diff.write_text("diff --git a/one.swift b/one.swift\n--- a/one.swift\n+++ b/one.swift\n@@ -1 +1 @@\n-let a = 1\n+let a = 2\n"
                        "diff --git a/two.swift b/two.swift\n--- a/two.swift\n+++ b/two.swift\n@@ -1 +1 @@\n-let b = 3\n+let b = 4\n")
        request("session.overlay.open", identity, {"textFile": str(diff)})
        wait_for(lambda: text().get("files", {}).get("count") == 2, "two-file diff did not report its file list")
        file_button = wait_for(lambda: next((item for item in collect(app)
                                            if item.get_name().startswith("File 1 of 2:")), None), "diff GUI file chooser missing")
        activate(file_button)
        entry = wait_for(lambda: next((item for item in collect(app, role="entry") if item.get_name() != "Find"), None), "diff chooser has no filter entry")
        type_x11_text("two", process.pid)
        match = wait_for(lambda: next((item for item in collect(app) if "two.swift" in item.get_name()), None), "diff file filter did not find two.swift")
        press_x11_key("Return", process.pid)
        wait_for(lambda: text().get("files", {}).get("current") == 2, "GUI file selection did not navigate to the second file")
        capture("diff-file-navigation")
        request("session.overlay.close", identity)

        request("session.select", identity)
        mouse_click(lambda: sidebar_session_row(app, "GUI acceptance"), process.pid, button="right")
        activate(button("Convert to Companion"))
        wait_for(lambda: row(identity).get("parent"), "row-menu conversion did not preserve and nest the running session")
        destination = request("session.new", args={"name": "GUI destination"})["id"]
        request("session.select", identity)

        def companion_row():
            return sidebar_session_row(app, "GUI acceptance")

        wait_for_stable_row(companion_row)
        # #527: conversion inserts the parent's row, so the pointer parked by the first click sits one row above the
        # companion. Dwelling past GTK's 500 ms tooltip delay maps that row's tooltip over the companion's centre
        # every run instead of only on slow runners. One click, no offset sweep: it must reach the row itself.
        time.sleep(0.8)

        def require_tooltip(x, y):
            assert override_redirect_windows_at(x, y), (
                "precondition: no override-redirect window (the parked pointer's tooltip) covered the press point "
                "after the dwell, so this click would not exercise #527")

        covering = []
        right_click(companion_row, process.pid, before_move=require_tooltip,
                    before_press=lambda x, y: covering.extend(override_redirect_windows_at(x, y)))
        move_under = button("Move Under…", required=False)
        assert move_under is not None, (
            f"missing real GUI button: Move Under… (override-redirect windows over the press point: {covering or 'none'})")
        assert not covering, f"Move Under… opened, but the press point was under {covering}"
        activate(move_under)
        type_x11_text("GUI destination", process.pid)
        wait_for(lambda: collect(app, role="label", name="GUI destination"), "companion destination chooser missing")
        press_x11_key("Return", process.pid)
        wait_for(lambda: row(identity).get("parent") == destination, "GUI companion move did not reparent the same session")
        assert int(marker.read_text()) == pid and Path(f"/proc/{pid}").exists(), "GUI placement replaced the running program"
        destination_name = "GUI drag destination"
        destination = request("session.new", args={"name": destination_name})["id"]
        request("session.select", identity)
        # Aim below the label center, as in atspi_v0441_audit.py: the nesting band is a 28px row's middle third.
        mouse_drag(lambda: sidebar_session_row_label(app, "GUI acceptance"),
                   lambda: sidebar_session_row_label(app, destination_name), process.pid, target_fraction=0.7)
        wait_for(lambda: row(identity).get("parent") == destination, "pointer drag did not reparent the companion")
        assert int(marker.read_text()) == pid and Path(f"/proc/{pid}").exists(), "pointer drag replaced the running program"
        capture("companion-reparented")
        request("session.status", identity, {"status": "blocked"})
        request("session.status", destination, {"status": "active", "shape": "checkmark"})
        request("session.collapse", destination)
        request("session.select", destination)
        wait_for(lambda: collect(app, role="label", name="▤") and collect(app, role="label", name="✔"),
                 "folded urgency marker or checkmark glyph was not visible")
        capture("folded-status-light")
        request("theme.set", args={"name": "Catppuccin Mocha"})
        wait_for(lambda: collect(app, role="label", name="▤"), "folded marker disappeared in dark theme")
        def disclosure_has_contrast():
            from x11_capture import capture
            disclosure = collect(sidebar_session_row(app, destination_name), role="push button", name="Fold or unfold companions")[0]
            bounds = disclosure.get_component_iface().get_extents(Atspi.CoordType.WINDOW)
            frame = collect(app, role="frame")[0].get_component_iface().get_extents(Atspi.CoordType.WINDOW)
            geometry = dict(line.split("=", 1) for line in subprocess.check_output(
                ["xdotool", "getactivewindow", "getwindowgeometry", "--shell"], text=True).splitlines())
            center_x = int(geometry["X"]) + bounds.x - frame.x + bounds.width // 2
            center_y = int(geometry["Y"]) + bounds.y - frame.y + bounds.height // 2
            pixels = capture()
            data, stride = pixels.get_pixels(), pixels.get_rowstride()
            return sum(1 for y in range(center_y - 6, center_y + 6)
                       for x in range(center_x - 6, center_x + 6)
                       if max(data[y * stride + x * 3:y * stride + x * 3 + 3]) < 100) > 4
        wait_for(disclosure_has_contrast, "selected companion fold triangle lost contrast on light selection", timeout=3)
        capture("folded-status-dark")
        request("session.status", identity, {"status": "idle"})
        request("notify", identity, {"title": "Hidden child", "body": "Unread only"})
        wait_for(lambda: row(identity).get("unseen") == 1, "unread companion fixture did not receive a badge")
        assert not collect(app, role="label", name="▤"), "unread-only companion incorrectly showed a status marker"

        print("OK: real GUI JSONL expansion/wrap, diff-file selection, search focus across theme changes, companion conversion/reparenting")
    except Exception:
        capture("failure")
        print("Rendered text:", repr(rendered_text()), flush=True)
        describe_tree(app)
        raise
    finally:
        stop(process)
