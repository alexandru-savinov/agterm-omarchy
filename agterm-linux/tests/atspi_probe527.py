"""Issue #527 measurement probe (probe/527-ab branch only; never merged).

Repeats the v0430-gui companion sequence ITERATIONS times per arm, with no dy sweep and no scenario retry,
and records whether the second right-click on the companion row opens the row menu ("Move Under…").

Arms (one scenario each, so every arm gets its own app instance):
  A  click 2 = the unmodified harness `right_click(..., dy=0)` (`xdotool mousemove X Y click 3`).
  B  real-user path: stepped hover onto the row, real right-click, "Convert to Companion" chosen with the
     KEYBOARD (Down until focused, Return), then click 2 = bare `xdotool click 3` with no mousemove.
     The app has no keyboard path that opens a session-row menu (rows are focusable=FALSE); Shift+F10 and
     Menu are tried once per run and reported.
  C  click 2 = the proposed fix, one chain: `xdotool mousemove X-1 Y-1 mousemove --sync X Y click 3`.
  X  red control: arm C, but waiting for a menu item that does not exist. Must report opened=0/N.

Evidence per click comes from the app's stderr (shared file named by AGTERM_UI_APP_STDERR): the temporary
`AB527-TRACE` lines in onSessionRowContextClick/showRowContextMenu, plus GDK_DEBUG=events lines if this
GTK build honours them. The slice of stderr written between "before click 2" and "after the 3 s wait" is
printed to stdout, filtered, so it lands in the job log even when the job passes.
"""

import os
import re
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
    assert arm in ("A", "B", "C", "X"), arm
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
        """Labels on top-level accessibles other than the main frame (a mapped GtkTooltipWindow shows up here)."""
        labels = []
        for index in range(app.get_child_count()):
            try:
                top = app.get_child_at_index(index)
                if top.get_role_name() == "frame":
                    continue
                labels += [f"{top.get_role_name()}:{label.get_name()}" for label in collect(top, role="label")]
            except Exception:
                pass
        return labels

    def menu_items():
        items = [item for item in collect(app) if item.get_role_name() in MENU_ROLES and item.get_name() in ROW_MENU_ITEMS]
        return items

    def highlighted(item):
        states = item.get_state_set()
        return any(states.contains(state) for state in (Atspi.StateType.FOCUSED, Atspi.StateType.SELECTED,
                                                         Atspi.StateType.ARMED))

    def keyboard_convert(number):
        """Keyboard only (never do_action): Down until 'Convert to Companion' is highlighted, then Return.
        GTK may publish no highlight state on popover items; then navigate by the item's menu position."""
        names = [item.get_name() for item in menu_items()]
        target = names.index("Convert to Companion") if "Convert to Companion" in names else 0
        for presses in range(1, 10):
            xdo("key", "Down")
            time.sleep(0.15)
            items = menu_items()
            if number == 0 and presses <= 2:
                out(f"AB527 kb-states i={number} press={presses} " + "; ".join(
                    f"{item.get_name()}={[str(state).rsplit('.', 1)[-1] for state in item.get_state_set().get_states()]}"
                    for item in items))
            lit = [item.get_name() for item in items if highlighted(item)]
            if lit == ["Convert to Companion"]:
                xdo("key", "Return")
                return f"state:{presses}"
            if lit:
                continue
            if presses == 1:
                for _ in range(target):
                    xdo("key", "Down")
                    time.sleep(0.15)
                xdo("key", "Return")
                return f"position:{1 + target}(menu={names})"
        raise AssertionError("keyboard never highlighted 'Convert to Companion' after 9 Down")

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
        nonlocal tree_dumped
        record = {"i": number, "opened": False, "tooltip": False, "handler": 0, "presented": 0,
                  "gdk_events": 0, "error": None}
        nonlocal process, app
        identity = destination = None
        try:
            xdo("mousemove", "0", "0")  # click 1 always arrives with real motion
            process, app = launch(env)  # fresh app per iteration: no state carries between iterations
            record["main_window"] = subprocess.run(["xdotool", "getactivewindow"], capture_output=True,
                                                   text=True, check=False).stdout.strip()
            identity = request("session.new", args={"name": SOURCE_NAME})["id"]
            request("session.select", identity)
            wait_for(source_row, "source row missing")
            wait_for_stable_row(source_row)
            record["extents1"] = row_extents(source_row)
            if arm == "B":
                x, y, _ = row_target(source_row)
                for step in (40, 20, 8, 2, 0):  # a real hover: several distinct motion events onto the row
                    xdo("mousemove", "--sync", str(x + step), str(y))
                time.sleep(0.3)
                xdo("click", "3")
                wait_for(lambda: menu_item("Convert to Companion"), "click 1 opened no menu")
                record["kb"] = keyboard_convert(number)
            else:
                mouse_click(source_row, process.pid, button="right")
                activate(wait_for(lambda: menu_item("Convert to Companion"), "click 1 opened no menu"))
            wait_for(lambda: (row(identity) or {}).get("parent"), "conversion did not nest the session")
            destination = request("session.new", args={"name": DESTINATION_NAME})["id"]
            request("session.select", identity)
            wait_for_stable_row(source_row)
            wait_for(lambda: menu_item(MOVE_UNDER) is None and menu_item("Convert to Companion") is None,
                     "a row menu node was still present before click 2", timeout=3)
            time.sleep(0.8)
            labels = tooltip_labels()
            record["tooltip"] = any(label.endswith(":" + SOURCE_NAME) for label in labels)
            record["tooltip_labels"] = labels
            if not tree_dumped:
                tree_dumped = True
                out(f"AB527 tree-after-dwell arm={arm} i={number} (tooltip rule check)")
                describe_tree(app)
            x, y, extents2 = row_target(source_row)
            record["extents2"] = extents2
            px, py = pointer()
            record["pointer_delta"] = (px - x, py - y)
            record["target"] = (x, y)
            offset = stderr_offset()
            if arm == "A":
                right_click(source_row, process.pid, dy=0)
            elif arm == "B":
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
