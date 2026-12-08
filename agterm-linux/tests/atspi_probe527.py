"""Issue #527 measurement probe (probe/527-ab branch only; never merged).

Repeats the v0430-gui companion sequence ITERATIONS times per arm, with no dy sweep and no scenario retry,
and records whether the second right-click on the companion row opens the row menu ("Move Under…").

Arms (one scenario each; every iteration launches a fresh app on a fresh state directory):
  A  click 2 = the unmodified harness `right_click(..., dy=0)` (`xdotool mousemove X Y click 3`).
  B  click 2 = a real user's hover (leave the row, come back in synchronized steps), 0.8 s dwell, then a bare
     `xdotool click 3` with no mousemove right before it. The app has no keyboard path that opens a session menu
     (rows are focusable=FALSE; Shift+F10 and Menu are tried once per run), and keyboard choice of "Convert to
     Companion" never converted in run 48156160948, so B converts over AT-SPI like A and C.
  C  click 2 = the proposed fix, one chain: `xdotool mousemove X-1 Y-1 mousemove --sync X Y click 3`.
  D  click 2 = bare `xdotool click 3` at the parked spot (no mousemove at all after click 1).
  E  click 2 = stepped `--sync` moves straight down from the parked spot to the new row centre, then click 3.
  X  red control: arm C, but waiting for a menu item that does not exist. Must report opened=0/N.

Evidence per click comes from the app's stderr (shared file named by AGTERM_UI_APP_STDERR): the temporary
`AB527-TRACE` lines in onSessionRowContextClick/showRowContextMenu, plus GDK_DEBUG=events lines if this
GTK build honours them. The slice of stderr written between "before click 2" and "after the 3 s wait" is
printed to stdout, filtered, so it lands in the job log even when the job passes.
"""

import os
import ctypes
import ctypes.util
import re
import shutil
import subprocess
import time

from atspi_smoke import (Atspi, activate, collect, describe_tree, launch, mouse_click, press_escape,
                         raw_control_json, right_click, sidebar_session_row, stop, wait_for)
from atspi_v0430_gui import wait_for_stable_row


ITERATIONS = int(os.environ.get("AB527_ITERATIONS", "20"))
SOURCE_NAME = "GUI acceptance"
DESTINATION_NAME = "GUI destination"
MOVE_UNDER = "Move Under…"
NEGATIVE_ITEM = "Move Under (AB527 negative control)…"
MENU_ROLES = ("push button", "toggle button", "button", "menu item")
ROW_MENU_ITEMS = ("Move Under…", "Rename", "Copy Name", "Duplicate Session", "Convert to Companion",
                  "Convert to Session", "Flag", "Unflag", "Close Session")
EVENT_LINE = re.compile(r"AB527-TRACE|button|press|release|motion|enter|leave|crossing|grab|focus|popup|tooltip",
                        re.IGNORECASE)
GDK_EVENT_LINE = re.compile(r"(button|motion|enter|leave|crossing).*(notify|press|release)|"
                            r"(notify|press|release).*(button|motion|enter|leave)", re.IGNORECASE)


class _XWindowAttributes(ctypes.Structure):
    _fields_ = [("x", ctypes.c_int), ("y", ctypes.c_int), ("width", ctypes.c_int), ("height", ctypes.c_int),
                ("border_width", ctypes.c_int), ("depth", ctypes.c_int), ("visual", ctypes.c_void_p),
                ("root", ctypes.c_ulong), ("class_", ctypes.c_int), ("bit_gravity", ctypes.c_int),
                ("win_gravity", ctypes.c_int), ("backing_store", ctypes.c_int), ("backing_planes", ctypes.c_ulong),
                ("backing_pixel", ctypes.c_ulong), ("save_under", ctypes.c_int), ("colormap", ctypes.c_ulong),
                ("map_installed", ctypes.c_int), ("map_state", ctypes.c_int), ("all_event_masks", ctypes.c_long),
                ("your_event_mask", ctypes.c_long), ("do_not_propagate_mask", ctypes.c_long),
                ("override_redirect", ctypes.c_int), ("screen", ctypes.c_void_p)]


class _XClassHint(ctypes.Structure):
    _fields_ = [("res_name", ctypes.c_char_p), ("res_class", ctypes.c_char_p)]


class X11:
    """Direct libX11 reads (xwininfo/xprop equivalents; x11-utils is not in the CI image)."""
    MAP_STATES = {0: "IsUnmapped", 1: "IsUnviewable", 2: "IsViewable"}

    def __init__(self):
        lib = ctypes.cdll.LoadLibrary(ctypes.util.find_library("X11") or "libX11.so.6")
        lib.XOpenDisplay.restype = ctypes.c_void_p
        lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
        lib.XDefaultRootWindow.restype = ctypes.c_ulong
        lib.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
        lib.XQueryTree.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
                                   ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.POINTER(ctypes.c_ulong)),
                                   ctypes.POINTER(ctypes.c_uint)]
        lib.XGetWindowAttributes.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(_XWindowAttributes)]
        lib.XTranslateCoordinates.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_int,
                                              ctypes.c_int, ctypes.POINTER(ctypes.c_int),
                                              ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_ulong)]
        lib.XInternAtom.restype = ctypes.c_ulong
        lib.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
        lib.XGetAtomName.restype = ctypes.c_void_p
        lib.XGetAtomName.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        lib.XGetWindowProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_long,
                                           ctypes.c_long, ctypes.c_int, ctypes.c_ulong,
                                           ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_int),
                                           ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_ulong),
                                           ctypes.POINTER(ctypes.c_void_p)]
        lib.XGetClassHint.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(_XClassHint)]
        lib.XFree.argtypes = [ctypes.c_void_p]
        lib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib = lib
        self.display = lib.XOpenDisplay(None)
        assert self.display, "XOpenDisplay failed"
        self.root = lib.XDefaultRootWindow(self.display)
        self.type_atom = lib.XInternAtom(self.display, b"_NET_WM_WINDOW_TYPE", 0)
        # Errors on a destroyed window must not kill the probe.
        handler = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(lambda display, event: 0)
        self._handler = handler
        lib.XSetErrorHandler(handler)

    def atom_name(self, atom):
        pointer = self.lib.XGetAtomName(self.display, atom)
        if not pointer:
            return str(atom)
        name = ctypes.string_at(pointer).decode()
        self.lib.XFree(pointer)
        return name

    def describe(self, window):
        window = int(window)
        self.lib.XSync(self.display, 0)
        attributes = _XWindowAttributes()
        if not self.lib.XGetWindowAttributes(self.display, window, ctypes.byref(attributes)):
            return {"id": window, "exists": False}
        rx, ry, child = ctypes.c_int(), ctypes.c_int(), ctypes.c_ulong()
        self.lib.XTranslateCoordinates(self.display, window, self.root, 0, 0, ctypes.byref(rx), ctypes.byref(ry),
                                       ctypes.byref(child))
        actual, fmt, count, after, data = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_ulong(), ctypes.c_ulong(), ctypes.c_void_p()
        types = []
        if self.lib.XGetWindowProperty(self.display, window, self.type_atom, 0, 16, 0, 0, ctypes.byref(actual),
                                       ctypes.byref(fmt), ctypes.byref(count), ctypes.byref(after),
                                       ctypes.byref(data)) == 0 and data.value:
            if fmt.value == 32:
                atoms = ctypes.cast(data, ctypes.POINTER(ctypes.c_ulong))
                types = [self.atom_name(atoms[index]).removeprefix("_NET_WM_WINDOW_TYPE_") for index in range(count.value)]
            self.lib.XFree(data)
        hint = _XClassHint()
        wm_class = None
        if self.lib.XGetClassHint(self.display, window, ctypes.byref(hint)):
            wm_class = ((hint.res_name or b"").decode(), (hint.res_class or b"").decode())
        return {"id": window, "geometry": f"{attributes.width}x{attributes.height}+{rx.value}+{ry.value}",
                "map_state": self.MAP_STATES.get(attributes.map_state, attributes.map_state),
                "override_redirect": bool(attributes.override_redirect), "type": types, "wm_class": wm_class}

    def mapped_override_redirect(self):
        root, parent, children, count = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.POINTER(ctypes.c_ulong)(), ctypes.c_uint()
        self.lib.XSync(self.display, 0)
        if not self.lib.XQueryTree(self.display, self.root, ctypes.byref(root), ctypes.byref(parent),
                                   ctypes.byref(children), ctypes.byref(count)):
            return []
        ids = [children[index] for index in range(count.value)]
        if children:
            self.lib.XFree(children)
        found = []
        for window in ids:
            info = self.describe(window)
            if info.get("override_redirect") and info.get("map_state") == "IsViewable":
                found.append(info)
        return found


def external_tool_lines(window):
    """xwininfo/xprop output when the image has them; otherwise say so (the ctypes reads above are the record)."""
    lines = []
    for command in (["xwininfo", "-id", str(window)], ["xprop", "-id", str(window), "_NET_WM_WINDOW_TYPE", "WM_CLASS"]):
        if shutil.which(command[0]):
            reply = subprocess.run(command, capture_output=True, text=True, check=False)
            lines += [line.strip() for line in reply.stdout.splitlines()
                      if any(key in line for key in ("geometry", "Map State", "Override", "_NET_WM_WINDOW_TYPE", "WM_CLASS",
                                                      "Absolute upper-left", "Width", "Height"))]
        else:
            lines.append(f"{command[0]}: not installed in this image")
    return lines


def out(line):
    print(line, flush=True)


def stderr_path():
    return os.environ.get("AGTERM_UI_APP_STDERR")


def stderr_offset():
    path = stderr_path()
    try:
        return os.path.getsize(path) if path else 0
    except OSError:
        return 0


def stderr_since(offset):
    path = stderr_path()
    if not path:
        return []
    try:
        with open(path, "rb") as source:
            source.seek(offset)
            return source.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return []


def pointer():
    reply = subprocess.run(["xdotool", "getmouselocation", "--shell"], capture_output=True, text=True, check=False)
    values = dict(line.split("=", 1) for line in reply.stdout.splitlines() if "=" in line)
    return int(values.get("X", -1)), int(values.get("Y", -1))


def xdo(*arguments):
    subprocess.run(["xdotool", *arguments], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def row_extents(node_provider):
    node = node_provider()
    component = node.get_component_iface() if node else None
    if not component:
        return None
    bounds = component.get_extents(Atspi.CoordType.WINDOW)
    return bounds.x, bounds.y, bounds.width, bounds.height


def row_target(node_provider):
    """The exact pixel `mouse_click` aims at for a list-item row at dy=0, x_fraction=0.5 (same arithmetic)."""
    local = row_extents(node_provider)
    assert local, "row exposed no extents"
    geometry = subprocess.check_output(["xdotool", "getactivewindow", "getwindowgeometry", "--shell"], text=True)
    origin = dict(line.split("=", 1) for line in geometry.splitlines() if "=" in line)
    x = int(origin["X"]) + local[0] + max(1, int(local[2] * 0.5))
    y = int(origin["Y"]) + local[1] + max(1, local[3] // 2)
    return x, y, local


def verify_probe527(env, state, arm):
    assert arm in ("A", "B", "C", "D", "E", "X"), arm
    x11 = X11()
    # Event tracing for the app under test only. atspi_smoke.main() scrubs ambient GDK_DEBUG; LinuxGdkPolicy
    # appends its own 4.14 tokens to this value rather than replacing it.
    env = dict(env, GDK_DEBUG="events")
    process = app = None
    expected = NEGATIVE_ITEM if arm == "X" else MOVE_UNDER
    results = []
    keyboard_menu = {}
    tree_dumped = False

    def request(command, target=None, args=None):
        reply = raw_control_json(env, {"cmd": command, "target": target, "args": args or {}})
        assert reply["ok"], reply
        return reply.get("result", {})

    def sessions():
        return [item for workspace in request("tree")["tree"]["workspaces"] for item in workspace["sessions"]]

    def row(identity):
        return next((item for item in sessions() if item["id"] == identity), None)

    def menu_item(name):
        return next((item for item in collect(app, name=name) if item.get_role_name() in MENU_ROLES), None)

    def any_row_menu_item():
        return next((name for name in ROW_MENU_ITEMS if menu_item(name) is not None), None)

    def source_row():
        return sidebar_session_row(app, SOURCE_NAME)

    def tooltip_labels():
        """Labels on every top-level accessible after the main window (a mapped GtkTooltipWindow shows up here)."""
        labels = []
        for index in range(1, app.get_child_count()):
            try:
                top = app.get_child_at_index(index)
                labels += [f"{index}:{top.get_role_name()}:{label.get_name()}" for label in collect(top, role="label")]
            except Exception:
                pass
        return labels

    def probe_keyboard_menu():
        """Once per arm-B run: does any key open the session-row menu? (Expected: no.)"""
        identity = request("session.new", args={"name": SOURCE_NAME})["id"]
        request("session.select", identity)
        wait_for(source_row, "keyboard-menu fixture row missing")
        for key in ("shift+F10", "Menu"):
            xdo("key", "--clearmodifiers", key)
            opened = wait_for(any_row_menu_item, "", timeout=1.5, required=False)
            keyboard_menu[key] = opened or "none"
            press_escape(process.pid)
            wait_for(lambda: any_row_menu_item() is None, "keyboard probe left a row menu open", timeout=3)
        request("session.close", identity)
        wait_for(lambda: row(identity) is None, "keyboard-menu fixture session did not close")
        out(f"AB527 keyboard-menu arm=B shift+F10={keyboard_menu['shift+F10']} Menu={keyboard_menu['Menu']}")

    def iteration(number):
        nonlocal tree_dumped, process, app, env
        record = {"i": number, "opened": False, "tooltip": False, "handler": 0, "presented": 0,
                  "gdk_events": 0, "error": None}
        identity = destination = None
        try:
            xdo("mousemove", "0", "0")  # click 1 always arrives with real motion
            # A fresh state directory too: a relaunch on the same one restores the previous iteration's sessions.
            iteration_state = os.path.join(state, f"i{number}")
            os.makedirs(iteration_state, exist_ok=True)
            env = dict(env, AGTERM_STATE_DIR=iteration_state,
                       AGTERM_CONTROL_SOCKET=os.path.join(iteration_state, "agterm.sock"))
            process, app = launch(env)  # fresh app per iteration: no state carries between iterations
            record["main_window"] = subprocess.run(["xdotool", "getactivewindow"], capture_output=True,
                                                   text=True, check=False).stdout.strip()
            identity = request("session.new", args={"name": SOURCE_NAME})["id"]
            request("session.select", identity)
            wait_for(source_row, "source row missing")
            wait_for_stable_row(source_row)
            record["extents1"] = row_extents(source_row)
            mouse_click(source_row, process.pid, button="right")
            activate(wait_for(lambda: menu_item("Convert to Companion"), "click 1 opened no menu"))
            wait_for(lambda: (row(identity) or {}).get("parent"), "conversion did not nest the session")
            time.sleep(0.3)
            record["extents_conv"] = row_extents(source_row)
            destination = request("session.new", args={"name": DESTINATION_NAME})["id"]
            request("session.select", identity)
            wait_for_stable_row(source_row)
            wait_for(lambda: menu_item(MOVE_UNDER) is None and menu_item("Convert to Companion") is None,
                     "a row menu node was still present before click 2", timeout=3)
            if arm == "B":
                # A real user's hover: leave the row, then come back in distinct synchronized steps.
                hx, hy, _ = row_target(source_row)
                for step in (60, 30, 12, 4, 0):
                    xdo("mousemove", "--sync", str(hx + step), str(hy - step))
            time.sleep(0.8)
            if not tree_dumped:
                tree_dumped = True
                out(f"AB527 tree-after-dwell arm={arm} i={number} (tooltip rule check)")
                describe_tree(app)
            x, y, extents2 = row_target(source_row)
            record["extents2"] = extents2
            px, py = pointer()
            record["pointer_delta"] = (px - x, py - y)
            record["target"] = (x, y)
            record["row_under_pointer"] = row_under(px, py)
            record["row_under_target"] = row_under(x, y)
            record["ovr_before"] = [f"{item['id']}:{item['geometry']}:{','.join(item['type'])}:{item['wm_class']}"
                                    for item in x11.mapped_override_redirect()]
            # Replaces the AT-SPI label detector, which never saw the tooltip: a mapped TOOLTIP-typed X window.
            record["tooltip"] = any(":TOOLTIP" in entry for entry in record["ovr_before"])
            names = {item["id"]: item.get("name") for item in sessions()}
            offset = stderr_offset()
            if arm == "A":
                right_click(source_row, process.pid, dy=0)
            elif arm in ("B", "D"):
                xdo("click", "3")  # B: after its hover-back; D: at the parked spot, no mousemove at all
            elif arm == "E":
                # Straight down from the parked spot to the new row centre in distinct synchronized steps.
                steps = list(range(py + 4, y, 4)) + [y] if y > py else list(range(py - 4, y, -4)) + [y]
                for step_y in steps:
                    xdo("mousemove", "--sync", str(px), str(step_y))
                record["e_steps"] = len(steps)
                xdo("click", "3")
            else:
                ax = x - 1 if x > 0 else x + 1
                ay = y - 1 if y > 0 else y + 1
                started = time.monotonic()
                xdo("mousemove", str(ax), str(ay), "mousemove", "--sync", str(x), str(y), "click", "3")
                record["chain_ms"] = round((time.monotonic() - started) * 1000, 1)
            record["opened"] = wait_for(lambda: menu_item(expected), "", timeout=3, required=False) is not None
            if not record["opened"]:
                record["other_menu"] = any_row_menu_item()
            time.sleep(0.2)  # let the trailing trace/event lines land
            lines = stderr_since(offset)
            record["handler"] = sum("AB527-TRACE context-click" in line for line in lines)
            record["presented"] = sum("AB527-TRACE present-row-menu" in line for line in lines)
            record["gdk_events"] = sum(bool(GDK_EVENT_LINE.search(line)) and "AB527" not in line for line in lines)
            shown = [line for line in lines if EVENT_LINE.search(line)]
            presses = [match.group(1) for match in re.finditer(r"button press:\s*window (\d+)", "\n".join(lines))]
            record["press_windows"] = presses
            record["press_on_main"] = bool(presses) and presses[-1] == record.get("main_window")
            sids = re.findall(r"AB527-TRACE present-row-menu sid=([0-9A-Fa-f-]+)", "\n".join(lines))
            record["menu_session"] = [names.get(sid.lower(), names.get(sid, sid)) for sid in sids]
            for window in dict.fromkeys(presses):
                if window == record.get("main_window"):
                    continue
                info = x11.describe(window)
                record.setdefault("press_window_info", []).append(info)
                out(f"AB527 window arm={arm} i={number} press_window={window} after_press={info}")
                for line in external_tool_lines(window):
                    out(f"AB527 window |   {line}")
            out(f"AB527 trace arm={arm} i={number} stderr_lines={len(lines)} matched={len(shown)}")
            for line in shown[:40]:
                out(f"AB527 |   {line[:220]}")
            if len(shown) > 40:
                out(f"AB527 |   ... {len(shown) - 40} more matched lines")
        except Exception as error:  # keep measuring; the iteration records why it is invalid
            record["error"] = f"{type(error).__name__}: {error}"
        finally:
            try:
                if process is not None:
                    press_escape(process.pid)
                    stop(process)
            except Exception as error:
                record["error"] = (record["error"] or "") + f" | cleanup {type(error).__name__}: {error}"
            process = app = None
        out("AB527 iter " + " ".join(f"{key}={value!r}" for key, value in record.items()))
        return record

    def row_under(px, py):
        """Name of the sidebar row whose WINDOW extents contain the root point (px, py), or None."""
        geometry = subprocess.check_output(["xdotool", "getactivewindow", "getwindowgeometry", "--shell"], text=True)
        origin = dict(line.split("=", 1) for line in geometry.splitlines() if "=" in line)
        wx, wy = px - int(origin["X"]), py - int(origin["Y"])
        for item in collect(app, role="list item"):
            try:
                bounds = item.get_component_iface().get_extents(Atspi.CoordType.WINDOW)
                if bounds.x <= wx < bounds.x + bounds.width and bounds.y <= wy < bounds.y + bounds.height:
                    labels = [label.get_name() for label in collect(item, role="label") if label.get_name()]
                    return labels[0] if labels else "?"
            except Exception:
                pass
        return None

    def center_y(extents):
        return extents[1] + max(1, extents[3] // 2) if extents else None

    try:
        if arm == "B":
            launch_offset = stderr_offset()
            try:
                process, app = launch(env)
                for line in stderr_since(launch_offset):
                    if "GDK_DEBUG" in line:
                        out(f"AB527 gdk-debug-banner | {line[:220]}")
                probe_keyboard_menu()
            except Exception as error:
                out(f"AB527 keyboard-menu arm=B error={type(error).__name__}: {error}")
            finally:
                if process is not None:
                    stop(process)
                process = app = None
        for number in range(ITERATIONS):
            results.append(iteration(number))
    finally:
        valid = [item for item in results if not item["error"]]
        deltas = [abs(center_y(item["extents2"]) - center_y(item["extents1"]))
                  for item in valid if item.get("extents1") and item.get("extents2")]
        at_target = sum(1 for item in valid if item.get("pointer_delta") == (0, 0))
        summary = (f"AB527 arm={arm} opened={sum(item['opened'] for item in results)}/{ITERATIONS} "
                   f"tooltip={sum(item['tooltip'] for item in results)}/{ITERATIONS} "
                   f"handler={sum(1 for item in results if item['handler'])}/{ITERATIONS} "
                   f"presented={sum(1 for item in results if item['presented'])}/{ITERATIONS} "
                   f"pointer_at_target={at_target}/{len(valid)} "
                   f"extents_dy_max={max(deltas) if deltas else 'n/a'} "
                   f"gdk_events={'present' if any(item['gdk_events'] for item in results) else 'absent'} "
                   f"errors={len(results) - len(valid)} ran={len(results)}")
        kinds = {}
        for item in valid:
            for info in item.get("press_window_info", []):
                key = f"{info.get('geometry')}:{'/'.join(info.get('type') or ['?'])}:ovr={info.get('override_redirect')}"
                kinds[key] = kinds.get(key, 0) + 1
        menus = {}
        for item in valid:
            for name in item.get("menu_session") or ["none"]:
                menus[name] = menus.get(name, 0) + 1
        summary += f" press_window_kinds={kinds or 'main-only'} menu_session={menus}"
        if arm in ("C", "X"):
            chains = [item["chain_ms"] for item in valid if "chain_ms" in item]
            summary += (f" chain_ms_min={min(chains) if chains else 'n/a'} "
                        f"chain_ms_max={max(chains) if chains else 'n/a'}")
        summary += f" press_on_main={sum(1 for item in valid if item.get('press_on_main'))}/{len(valid)}"
        if arm == "B":
            summary += f" keyboard_menu={keyboard_menu or 'error'}"
        out(summary)
        if process is not None:
            stop(process)
    opened = sum(item["opened"] for item in results)
    errors = [item["error"] for item in results if item["error"]]
    assert not errors, f"AB527 arm={arm}: {len(errors)} invalid iteration(s), first: {errors[0]}"
    assert opened == ITERATIONS, f"AB527 arm={arm}: menu item {expected!r} opened {opened}/{ITERATIONS}"
    print(f"OK: AB527 arm={arm} opened {opened}/{ITERATIONS}")
