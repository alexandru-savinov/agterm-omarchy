"""Run the GTK scenario's companion menu call sites against fake accessibility and pointer input."""

import ast
import ctypes
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock


TESTS = Path(__file__).resolve().parents[2] / "agterm-linux/tests"
GUI_SOURCE = TESTS / "atspi_v0430_gui.py"
SESSION = "GUI acceptance"
NEIGHBOR = "Neighboring session"
CONVERT = "Convert to Companion"
MOVE = "Move Under…"
TOOLTIP = "12582933:59x31+287+257"
MENU_NAME = "Session context menu"


def load_menu_legs(namespace):
    gui = ast.parse(GUI_SOURCE.read_text())
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    helpers = [node for node in smoke.body if isinstance(node, ast.FunctionDef)
               and node.name in {"wait_for", "right_click", "collect", "named"}]
    exec(compile(ast.Module(body=helpers, type_ignores=[]), str(smoke_source), "exec"), namespace)

    helpers = [node for node in gui.body if isinstance(node, ast.FunctionDef)
               and node.name == "wait_for_stable_row"]
    scenario = next(node for node in gui.body if isinstance(node, ast.FunctionDef)
                    and node.name == "verify_v0430_gui")
    helpers += [node for node in scenario.body if isinstance(node, ast.FunctionDef)
                and node.name == "button"]
    exec(compile(ast.Module(body=helpers, type_ignores=[]), str(GUI_SOURCE), "exec"), namespace)

    # Slice by surrounding scenario steps so reverting a menu invocation still runs the old click.
    steps = next(node.body for node in scenario.body if isinstance(node, ast.Try))
    labels = [ast.unparse(node) for node in steps]
    overlay_closed = max(i for i, label in enumerate(labels)
                         if label == "request('session.overlay.close', identity)")
    destination_created = labels.index("destination = request('session.new', args={'name': 'GUI destination'})['id']")
    chooser_opened = labels.index("type_x11_text('GUI destination', process.pid)")
    return {CONVERT: steps[overlay_closed + 1:destination_created],
            MOVE: steps[destination_created + 1:chooser_opened]}


def accessible(role, name="", children=lambda: []):
    node = SimpleNamespace(name=name, get_name=lambda: name, get_role_name=lambda: role,
                           get_child_count=lambda: len(children()))
    node.get_parent = lambda: getattr(node, "parent", None)

    def child_at(index):
        child = children()[index]
        child.parent = node
        return child

    node.get_child_at_index = child_at
    return node


class Sidebar:
    def __init__(self, menu_item, *, opens=True, target_top=108, covering=(), tooltip=(TOOLTIP,)):
        self.menu_item = menu_item
        self.covering = list(covering)
        self.tooltip = list(tooltip)
        self.looked = []
        self.slept = []
        self.opens = opens
        self.target_top = target_top
        self.clock = 0.0
        self.samples = 0
        self.probes = []
        self.dismissed = []
        self.waits = []
        self.activated = []
        self.menu_owner = None
        self.rows = {name: self.session_row(name) for name in (SESSION, NEIGHBOR)}
        self.window = accessible("frame", "Fixture", children=lambda: list(self.rows.values()))
        self.app = accessible("application", children=lambda: [self.window])

    def session_row(self, name):
        def children():
            if self.menu_owner != name:
                return []
            buttons = [accessible("push button", "Close Session")]
            if name == SESSION and self.menu_item:
                buttons.append(accessible("push button", self.menu_item))
            return [accessible("panel", MENU_NAME, children=lambda: buttons)]

        row = accessible("list item", name, children)
        row.get_component_iface = lambda: SimpleNamespace(get_extents=self.bounds)
        return row

    def bounds(self, coordinates):
        self.samples += 1
        y = min(100, 94 + self.samples * 2)
        return SimpleNamespace(x=5, y=y, width=100, height=14)

    def click(self, provider, pid, window_title=None, button="right", dy=0, before_move=None, before_press=None):
        bounds = provider().get_component_iface().get_extents("screen")
        self.probes.append((dy, bounds.y))
        self.moved = False
        if before_move:
            before_move(bounds.x + bounds.width // 2, bounds.y + bounds.height // 2 + dy)
        self.moved = True
        if before_press:
            before_press(bounds.x + bounds.width // 2, bounds.y + bounds.height // 2 + dy)
        self.clicked_at = self.clock
        if button == "right" and self.opens and self.menu_owner is None:
            pointer_y = bounds.y + bounds.height // 2 + dy
            # The reported center is in the neighboring row's pixels, above the target.
            target_hit = self.target_top <= pointer_y < self.target_top + 14
            self.menu_owner = SESSION if target_hit else NEIGHBOR

    def escape(self, pid):
        self.dismissed.append(self.menu_owner)
        self.waits.append(self.clock - self.clicked_at)
        self.menu_owner = None

    def activate(self, button):
        self.activated.append(button.name)

    def sleep(self, seconds):
        self.slept.append((self.clock, seconds))
        self.clock += seconds

    def windows_at(self, x, y):
        self.looked.append("press" if self.moved else "dwell")
        return list(self.covering if self.moved else self.tooltip)

    def run_leg(self, action):
        namespace = dict(
            app=self.app, process=SimpleNamespace(pid=42), identity="fixture-session",
            request=Mock(), row=lambda identity: {"parent": self.activated},
            Atspi=SimpleNamespace(CoordType=SimpleNamespace(WINDOW="window")),
            time=SimpleNamespace(monotonic=lambda: self.clock, sleep=self.sleep),
            sidebar_session_row=lambda app, name: self.rows.get(name),
            mouse_click=self.click, press_escape=self.escape, activate=self.activate,
            override_redirect_windows_at=self.windows_at,
        )
        steps = load_menu_legs(namespace)[action]
        exec(compile(ast.Module(body=steps, type_ignores=[]), str(GUI_SOURCE), "exec"), namespace)


class SessionMenuTests(unittest.TestCase):
    def test_convert_to_companion_clicks_once_without_waiting_for_stable_bounds(self):
        sidebar = Sidebar(CONVERT, target_top=100)
        sidebar.run_leg(CONVERT)
        self.assertEqual(sidebar.probes, [(0, 96)])
        self.assertEqual(sidebar.dismissed, [])
        self.assertEqual(sidebar.activated, [CONVERT])

    def test_convert_to_companion_without_a_menu_keeps_the_original_failure(self):
        sidebar = Sidebar(CONVERT, opens=False)
        with self.assertRaisesRegex(AssertionError, f"^missing real GUI button: {CONVERT}$"):
            sidebar.run_leg(CONVERT)
        self.assertEqual(sidebar.probes, [(0, 96)])
        self.assertEqual(sidebar.dismissed, [])
        self.assertEqual(sidebar.activated, [])

    def test_move_under_opens_from_one_click_after_the_tooltip_dwell(self):
        sidebar = Sidebar(MOVE, target_top=100)
        sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.probes, [(0, 100)])
        self.assertIn(0.8, [seconds for _, seconds in sidebar.slept])
        self.assertGreaterEqual(sidebar.clicked_at, max(at + seconds for at, seconds in sidebar.slept if seconds == 0.8))
        self.assertEqual(sidebar.dismissed, [])
        self.assertEqual(sidebar.activated, [MOVE])

    def test_tooltip_is_required_over_the_press_point_before_the_pointer_moves(self):
        sidebar = Sidebar(MOVE, target_top=100, tooltip=())
        with self.assertRaisesRegex(AssertionError, "^precondition: no override-redirect window"):
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.looked, ["dwell"])
        self.assertEqual(sidebar.activated, [])

    def test_both_window_checks_run_on_a_passing_click(self):
        sidebar = Sidebar(MOVE, target_top=100)
        sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.looked, ["dwell", "press"])

    def test_neighboring_menu_fails_without_an_offset_sweep(self):
        sidebar = Sidebar(MOVE)
        with self.assertRaisesRegex(AssertionError, f"^missing real GUI button: {MOVE} "):
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.probes, [(0, 100)])
        self.assertEqual(sidebar.dismissed, [])
        self.assertEqual(sidebar.activated, [])

    def test_missing_menu_names_the_window_over_the_press_point(self):
        sidebar = Sidebar(None, target_top=100, covering=[TOOLTIP])
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertIn(f"missing real GUI button: {MOVE}", str(error.exception))
        self.assertIn(TOOLTIP, str(error.exception))
        self.assertEqual(sidebar.probes, [(0, 100)])

    def test_press_under_an_override_redirect_window_fails_even_when_the_menu_opens(self):
        sidebar = Sidebar(MOVE, target_top=100, covering=[TOOLTIP])
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertIn(f"press point was under ['{TOOLTIP}']", str(error.exception))
        self.assertEqual(sidebar.activated, [])


def load_smoke_functions(names, namespace):
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    nodes = [node for node in smoke.body if isinstance(node, (ast.ClassDef, ast.FunctionDef)) and node.name in names]
    exec(compile(ast.Module(body=nodes, type_ignores=[]), str(smoke_source), "exec"), namespace)
    return namespace


def load_window_reader(lib):
    namespace = {"ctypes": ctypes, "_X11": {"lib": lib, "display": 1, "root": 2, "handler": NO_OP_HANDLER}}
    return load_smoke_functions({"_XWindowAttributes", "override_redirect_windows_at"}, namespace)[
        "override_redirect_windows_at"]


PREVIOUS_HANDLER = 0xBEEF
NO_OP_HANDLER = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(lambda display, event: 0)
NO_OP_ADDRESS = ctypes.cast(NO_OP_HANDLER, ctypes.c_void_p).value


def handler_value(handler):
    return getattr(handler, "value", handler)


class FakeX11:
    def __init__(self, windows, tree_ok=True, attributes_error=None):
        self.windows = windows
        self.tree_ok = tree_ok
        self.attributes_error = attributes_error
        self.handlers = []
        self.array = (ctypes.c_ulong * max(1, len(windows)))(*windows)

    def XSetErrorHandler(self, handler):
        self.handlers.append(handler_value(handler))
        return PREVIOUS_HANDLER if len(self.handlers) == 1 else None

    def XSync(self, display, discard):
        pass

    def XFree(self, pointer):
        pass

    def XQueryTree(self, display, window, root, parent, children, count):
        if not self.tree_ok:
            return 0
        children._obj.contents = ctypes.c_ulong.from_buffer(self.array)
        count._obj.value = len(self.windows)
        return 1

    def XGetWindowAttributes(self, display, window, attributes):
        if self.attributes_error:
            raise self.attributes_error
        x, y, width, height, override, state = self.windows[window]
        target = attributes._obj
        target.x, target.y, target.width, target.height = x, y, width, height
        target.override_redirect, target.map_state = override, state
        return 1


class WindowReaderTests(unittest.TestCase):
    def test_the_no_op_error_handler_is_scoped_to_one_read(self):
        lib = FakeX11({11: (287, 257, 59, 31, 1, 2)})
        self.assertEqual(load_window_reader(lib)(295, 270), ["11:59x31+287+257"])
        self.assertEqual(lib.handlers, [NO_OP_ADDRESS, PREVIOUS_HANDLER])

    def test_the_previous_error_handler_is_restored_when_the_read_fails(self):
        lib = FakeX11({11: (287, 257, 59, 31, 1, 2)}, attributes_error=RuntimeError("window read failed"))
        with self.assertRaisesRegex(RuntimeError, "window read failed"):
            load_window_reader(lib)(295, 270)
        self.assertEqual(lib.handlers, [NO_OP_ADDRESS, PREVIOUS_HANDLER])

    def test_failed_tree_query_fails_closed(self):
        reader = load_window_reader(FakeX11({}, tree_ok=False))
        with self.assertRaisesRegex(AssertionError, "XQueryTree"):
            reader(295, 270)

    def test_only_viewable_override_redirect_windows_over_the_point_count(self):
        windows = {11: (287, 257, 59, 31, 1, 2), 12: (287, 257, 59, 31, 0, 2), 13: (287, 257, 59, 31, 1, 0),
                   14: (0, 0, 59, 31, 1, 2)}
        reader = load_window_reader(FakeX11(windows))
        self.assertEqual(reader(295, 270), ["11:59x31+287+257"])


class PressPointWaitTests(unittest.TestCase):
    def wait(self, readings, covering=("11:59x31+287+257",)):
        clock = SimpleNamespace(now=0.0)
        calls = []

        def reader(x, y):
            calls.append((x, y))
            return list(readings[min(len(calls), len(readings)) - 1])

        def sleep(seconds):
            clock.now += seconds

        namespace = {"override_redirect_windows_at": reader, "print": lambda *args, **kwargs: None,
                     "time": SimpleNamespace(monotonic=lambda: clock.now, sleep=sleep)}
        load_smoke_functions({"wait_for_press_point"}, namespace)["wait_for_press_point"](295, 270, list(covering))
        return calls, clock.now

    def test_press_waits_until_the_window_that_covered_the_point_is_gone(self):
        tooltip = ["11:59x31+287+257"]
        calls, waited = self.wait([tooltip, tooltip, []])
        self.assertEqual(len(calls), 3)
        self.assertLess(waited, 0.1)

    def test_an_unrelated_new_window_does_not_hold_the_press(self):
        calls, _ = self.wait([["12:124x31+265+287"]])
        self.assertEqual(len(calls), 1)

    def test_a_window_that_never_clears_gives_up_after_the_bound(self):
        calls, waited = self.wait([["11:59x31+287+257"]])
        self.assertGreaterEqual(waited, 2.0)
        self.assertLess(waited, 2.1)

    def test_nothing_covering_before_the_approach_reads_nothing(self):
        calls, _ = self.wait([["11:59x31+287+257"]], covering=())
        self.assertEqual(calls, [])


def real_mouse_click(reader, run, monotonic=lambda: 0.0, sleep=lambda seconds: None):
    """The AST-extracted X11 mouse_click with its approach and wait, a parked pointer and a row at (295, 270)."""
    def check_output(command, text):
        if "getmouselocation" in command:
            return "X=295\nY=240\nSCREEN=0\nWINDOW=7\n"
        return "WINDOW=7\nX=170\nY=100\nWIDTH=900\nHEIGHT=700\n"

    bounds = SimpleNamespace(x=28, y=156, width=194, height=28)
    node = SimpleNamespace(get_component_iface=lambda: SimpleNamespace(get_extents=lambda coordinates: bounds),
                           get_role=lambda: "list item")
    namespace = {
        "os": SimpleNamespace(environ={}), "shutil": SimpleNamespace(which=lambda name: None),
        "focus_window": lambda pid: None, "print": lambda *args, **kwargs: None, "POINTER_STEP": 4,
        "time": SimpleNamespace(monotonic=monotonic, sleep=sleep),
        "Atspi": SimpleNamespace(CoordType=SimpleNamespace(SCREEN="screen", WINDOW="window"),
                                 Role=SimpleNamespace(PUSH_BUTTON="push button")),
        "subprocess": SimpleNamespace(DEVNULL=None, TimeoutExpired=TimeoutError, check_output=check_output, run=run),
        "override_redirect_windows_at": reader,
    }
    mouse_click = load_smoke_functions({"mouse_click", "approach_pointer", "wait_for_press_point"},
                                       namespace)["mouse_click"]
    return lambda **hooks: mouse_click(lambda: node, 42, **hooks)


class PressAfterBoundTests(unittest.TestCase):
    def test_a_tooltip_that_never_unmaps_is_pressed_through_after_the_bound_and_the_scenario_fails(self):
        clock = SimpleNamespace(now=0.0)
        runs = []
        tooltip = "11:59x31+287+257"

        def sleep(seconds):
            clock.now += seconds

        def reader(x, y):
            return [tooltip]

        click = real_mouse_click(reader, lambda command, **options: runs.append((command, clock.now)),
                                 monotonic=lambda: clock.now, sleep=sleep)
        covering = []
        click(before_press=lambda x, y: covering.extend(reader(x, y)))
        approach, press = runs
        self.assertEqual(approach[0][:2], ["xdotool", "mousemove"])
        self.assertEqual(press[0], ["xdotool", "click", "3"])
        self.assertGreaterEqual(press[1] - approach[1], 1.99)
        self.assertEqual(covering, [tooltip])

        sidebar = Sidebar(MOVE, target_top=100, covering=covering)
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertIn(f"press point was under ['{tooltip}']", str(error.exception))


class HookOrderTests(unittest.TestCase):
    """The real mouse_click's X11 right-click order: before_move, snapshot, approach, wait, before_press, click."""

    def run_click(self):
        events = []
        readings = [["11:59x31+287+257"], []]

        def reader(x, y):
            events.append("reader")
            return list(readings.pop(0) if readings else [])

        def run(command, **options):
            events.append("click" if "click" in command else "approach")

        real_mouse_click(reader, run)(before_move=lambda x, y: events.append(("before_move", x, y)),
                                      before_press=lambda x, y: events.append(("before_press", x, y)))
        return [event if isinstance(event, str) else event[0] for event in events], events

    def test_before_move_runs_first_with_the_press_point(self):
        names, events = self.run_click()
        self.assertIn(("before_move", 295, 270), events)
        self.assertEqual(names[0], "before_move")
        self.assertLess(names.index("before_move"), names.index("reader"))
        self.assertLess(names.index("before_move"), names.index("approach"))

    def test_before_press_runs_after_the_wait_and_before_the_click(self):
        names, events = self.run_click()
        self.assertIn(("before_press", 295, 270), events)
        self.assertEqual(names, ["before_move", "reader", "approach", "reader", "before_press", "click"])


class _FakeXFunction:
    def __init__(self, result):
        self.result = result
        self.calls = []
        self.argtypes = self.restype = None

    def __call__(self, *args):
        self.calls.append(args)
        return self.result


class WindowReaderInitTests(unittest.TestCase):
    def test_xopendisplay_null_fails_closed(self):
        library = SimpleNamespace(XOpenDisplay=_FakeXFunction(None), XDefaultRootWindow=_FakeXFunction(2),
                                  XQueryTree=_FakeXFunction(1), XGetWindowAttributes=_FakeXFunction(0),
                                  XSync=_FakeXFunction(0), XFree=_FakeXFunction(0), XSetErrorHandler=_FakeXFunction(0))
        fake_ctypes = SimpleNamespace(**{name: getattr(ctypes, name) for name in dir(ctypes) if not name.startswith("__")})
        fake_ctypes.cdll = SimpleNamespace(LoadLibrary=lambda name: library)
        fake_ctypes.util = SimpleNamespace(find_library=lambda name: "libX11.so.6")
        state = {}
        reader = load_smoke_functions({"_XWindowAttributes", "override_redirect_windows_at"},
                                      {"ctypes": fake_ctypes, "_X11": state})["override_redirect_windows_at"]
        with self.assertRaisesRegex(AssertionError, "XOpenDisplay failed"):
            reader(295, 270)
        self.assertEqual(state, {})
        self.assertEqual(library.XSetErrorHandler.calls, [])


def load_mouse_click(environment):
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    nodes = [node for node in smoke.body if isinstance(node, ast.FunctionDef) and node.name == "mouse_click"]
    namespace = {"os": SimpleNamespace(environ=environment),
                 "shutil": SimpleNamespace(which=lambda name: f"/usr/bin/{name}")}
    exec(compile(ast.Module(body=nodes, type_ignores=[]), str(smoke_source), "exec"), namespace)
    return namespace["mouse_click"]


class PointerHookTests(unittest.TestCase):
    def test_hyprland_refuses_window_hooks_instead_of_skipping_them(self):
        mouse_click = load_mouse_click({"HYPRLAND_INSTANCE_SIGNATURE": "fixture"})
        for hook in ("before_move", "before_press"):
            with self.subTest(hook=hook), self.assertRaisesRegex(AssertionError, "X11 right-click"):
                mouse_click(lambda: None, 42, **{hook: lambda x, y: None})

    def test_left_clicks_refuse_window_hooks(self):
        mouse_click = load_mouse_click({})
        for hook in ("before_move", "before_press"):
            with self.subTest(hook=hook), self.assertRaisesRegex(AssertionError, "X11 right-click"):
                mouse_click(lambda: None, 42, button="left", **{hook: lambda x, y: None})


def load_approach(pointer, calls, run=None):
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    nodes = [node for node in smoke.body if (isinstance(node, ast.FunctionDef) and node.name == "approach_pointer")
             or (isinstance(node, ast.Assign) and any(getattr(target, "id", "") == "POINTER_STEP"
                                                      for target in node.targets))]
    fake = SimpleNamespace(
        DEVNULL=None, TimeoutExpired=TimeoutError,
        check_output=lambda command, text: f"X={pointer[0]}\nY={pointer[1]}\nSCREEN=0\nWINDOW=7\n",
        run=run or (lambda command, **options: calls.append(command)))
    namespace = {"subprocess": fake}
    exec(compile(ast.Module(body=nodes, type_ignores=[]), str(smoke_source), "exec"), namespace)
    return namespace["approach_pointer"]


class PointerApproachTests(unittest.TestCase):
    def path(self, pointer, target=(295, 270), top=256):
        calls = []
        load_approach(pointer, calls)(*target, top)
        self.assertEqual(len(calls), 1)
        moves = calls[0][1:]
        self.assertEqual(moves[0::4], ["mousemove"] * (len(moves) // 4))
        self.assertEqual(moves[1::4], ["--sync"] * (len(moves) // 4))
        return [(int(x), int(y)) for x, y in zip(moves[2::4], moves[3::4])]

    def assert_small_distinct_steps(self, pointer, points):
        for before, after in zip([pointer, *points], points):
            self.assertNotEqual(before, after)
            self.assertLessEqual(max(abs(after[0] - before[0]), abs(after[1] - before[1])), 4)

    def test_parked_pointer_above_the_row_walks_down_onto_its_centre(self):
        points = self.path((295, 240))
        self.assert_small_distinct_steps((295, 240), points)
        self.assertEqual(points[-1], (295, 270))

    def test_pointer_already_on_the_target_leaves_the_row_and_comes_back(self):
        points = self.path((295, 270))
        self.assert_small_distinct_steps((295, 270), points)
        self.assertLess(min(y for _, y in points), 256)
        self.assertEqual(points[-1], (295, 270))

    def test_a_stalled_approach_fails_as_an_assertion(self):
        def stall(command, **options):
            raise TimeoutError("xdotool --sync never returned")

        with self.assertRaisesRegex(AssertionError, "the pointer approach to 295,270 stalled"):
            load_approach((295, 240), [], run=stall)(295, 270, 256)

    def test_distant_pointer_never_jumps(self):
        points = self.path((0, 0))
        self.assert_small_distinct_steps((0, 0), points)
        self.assertEqual(points[-1], (295, 270))


if __name__ == "__main__":
    unittest.main()
