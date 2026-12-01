"""Run the GTK scenario's companion menu call sites against fake accessibility and pointer input."""

import ast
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
OFFSETS = (0, 8, -8, 16, 24)
MENU_NAME = "Session context menu"
MOVE_NOT_OPENED = "Move Under… context menu never opened after the bounded click probes"


def load_menu_legs(namespace):
    gui = ast.parse(GUI_SOURCE.read_text())
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    helpers = [node for node in smoke.body if isinstance(node, ast.FunctionDef)
               and node.name in {"wait_for", "right_click", "collect", "named"}]
    helpers += [node for node in smoke.body if isinstance(node, ast.Assign)
                and any(isinstance(target, ast.Name) and target.id == "ABSOLUTE_DYS" for target in node.targets)]
    exec(compile(ast.Module(body=helpers, type_ignores=[]), str(smoke_source), "exec"), namespace)

    helpers = [node for node in gui.body if isinstance(node, ast.FunctionDef)
               and node.name == "open_session_menu"]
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
    def __init__(self, menu_item, *, opens=True, close_session=True, target_top=108,
                 menu_name=MENU_NAME, menu_role="panel", detached=False,
                 action_role="push button", close_role="push button"):
        self.menu_item = menu_item
        self.opens = opens
        self.close_session = close_session
        self.target_top = target_top
        self.menu_name = menu_name
        self.menu_role = menu_role
        self.detached = detached
        self.action_role = action_role
        self.close_role = close_role
        self.clock = 0.0
        self.samples = 0
        self.probes = []
        self.dismissed = []
        self.activated = []
        self.menu_owner = None
        self.rows = {name: self.session_row(name) for name in (SESSION, NEIGHBOR)}
        self.window = accessible("frame", "Fixture", children=self.window_children)
        self.app = accessible("application", children=lambda: [self.window])

    def menu_children(self):
        buttons = [accessible(self.close_role, "Close Session")] if self.close_session else []
        if self.menu_item:
            buttons.append(accessible(self.action_role, self.menu_item))
        if self.menu_role is None:
            return buttons
        return [accessible(self.menu_role, self.menu_name, children=lambda: buttons)]

    def window_children(self):
        children = list(self.rows.values())
        if self.detached and self.menu_owner is not None:
            children.extend(self.menu_children())
        return children

    def session_row(self, name):
        def children():
            return self.menu_children() if self.menu_owner == name and not self.detached else []

        row = accessible("list item", name, children)
        row.get_component_iface = lambda: SimpleNamespace(get_extents=self.bounds)
        return row

    def bounds(self, coordinates):
        self.samples += 1
        y = min(100, 94 + self.samples * 2)
        return SimpleNamespace(x=5, y=y, width=100, height=14)

    def click(self, provider, pid, window_title=None, button="right", dy=0):
        bounds = provider().get_component_iface().get_extents("screen")
        self.probes.append((dy, bounds.y))
        if button == "right" and self.opens and self.menu_owner is None:
            pointer_y = bounds.y + bounds.height // 2 + dy
            # The reported center is in the neighboring row's pixels, above the target.
            target_hit = self.target_top <= pointer_y < self.target_top + 14
            self.menu_owner = SESSION if target_hit else NEIGHBOR

    def escape(self, pid):
        self.dismissed.append(self.menu_owner)
        self.menu_owner = None

    def activate(self, button):
        self.activated.append(button.name)

    def sleep(self, seconds):
        self.clock += seconds

    def run_leg(self, action):
        namespace = dict(
            app=self.app, process=SimpleNamespace(pid=42), identity="fixture-session",
            request=Mock(), row=lambda identity: {"parent": self.activated},
            Atspi=SimpleNamespace(CoordType=SimpleNamespace(WINDOW="window")),
            time=SimpleNamespace(monotonic=lambda: self.clock, sleep=self.sleep),
            sidebar_session_row=lambda app, name: self.rows.get(name),
            mouse_click=self.click, press_escape=self.escape, activate=self.activate,
        )
        steps = load_menu_legs(namespace)[action]
        exec(compile(ast.Module(body=steps, type_ignores=[]), str(GUI_SOURCE), "exec"), namespace)


class SessionMenuTests(unittest.TestCase):
    def assert_recovers_from_neighboring_menu(self, action):
        sidebar = Sidebar(action)
        sidebar.run_leg(action)
        self.assertEqual(sidebar.probes, [(0, 100), (8, 100)])
        self.assertEqual(sidebar.dismissed, [NEIGHBOR])
        self.assertEqual(sidebar.activated, [action])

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

    def test_move_under_recovers_from_neighboring_menu(self):
        self.assert_recovers_from_neighboring_menu(MOVE)

    def test_menu_that_never_opens_reports_exhausted_probes(self):
        sidebar = Sidebar(MOVE, opens=False)
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertEqual(str(error.exception), MOVE_NOT_OPENED)
        self.assertEqual([dy for dy, _ in sidebar.probes], list(OFFSETS))
        self.assertEqual(sidebar.activated, [])

    def test_open_menu_missing_move_under_reports_the_missing_button(self):
        sidebar = Sidebar(menu_item=None)
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.menu_owner, SESSION)
        self.assertEqual(str(error.exception), f"missing real GUI button: {MOVE}")
        self.assertEqual(sidebar.activated, [])

    def test_unnamed_popover_with_close_session_and_no_move_under_is_fatal(self):
        sidebar = Sidebar(None, menu_name="", target_top=100)
        with self.assertRaisesRegex(AssertionError, f"^missing real GUI button: {MOVE}$"):
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.probes, [(0, 100)])
        self.assertEqual(sidebar.dismissed, [])
        self.assertEqual(sidebar.activated, [])

    def test_unnamed_popover_without_actions_is_fatal(self):
        for role, detached in (("panel", False), ("grouping", False), ("popover", True),
                               ("menu", True), ("popup menu", True), ("window", True)):
            with self.subTest(role=role, detached=detached):
                sidebar = Sidebar(None, close_session=False, menu_name="", menu_role=role,
                                  detached=detached, target_top=100)
                with self.assertRaisesRegex(AssertionError, "^missing real GUI button: Close Session$"):
                    sidebar.run_leg(MOVE)
                self.assertEqual(sidebar.probes, [(0, 100)])
                self.assertEqual(sidebar.dismissed, [])
                self.assertEqual(sidebar.activated, [])

    def test_context_action_without_a_popover_node_is_fatal(self):
        for action in ("Close Session", "New Companion", CONVERT, "Duplicate Session"):
            with self.subTest(action=action):
                sidebar = Sidebar(action, close_session=False, menu_role=None, target_top=100)
                missing = MOVE if action == "Close Session" else "Close Session"
                with self.assertRaisesRegex(AssertionError, f"^missing real GUI button: {missing}$"):
                    sidebar.run_leg(MOVE)
                self.assertEqual(sidebar.probes, [(0, 100)])
                self.assertEqual(sidebar.activated, [])

    def test_plain_window_with_no_menu_or_actions_is_retryable(self):
        sidebar = Sidebar(None, opens=False, close_session=False)
        with self.assertRaisesRegex(AssertionError, f"^{MOVE_NOT_OPENED}$"):
            sidebar.run_leg(MOVE)
        self.assertEqual([dy for dy, _ in sidebar.probes], list(OFFSETS))
        self.assertEqual(sidebar.activated, [])

    def test_unnamed_popover_with_move_under_activates_it(self):
        for role, detached, action_role in (("panel", False, "push button"),
                                            ("popup menu", True, "toggle button"),
                                            (None, False, "button")):
            with self.subTest(role=role, detached=detached, action_role=action_role):
                sidebar = Sidebar(MOVE, menu_name="", menu_role=role, detached=detached, target_top=100,
                                  action_role=action_role, close_role="menu item" if detached else "push button")
                sidebar.run_leg(MOVE)
                self.assertEqual(sidebar.probes, [(0, 100)])
                self.assertEqual(sidebar.activated, [MOVE])

    def test_open_popover_with_move_under_menu_item_is_fatal(self):
        sidebar = Sidebar(MOVE, target_top=100, action_role="menu item")
        with self.assertRaisesRegex(AssertionError, f"^missing real GUI button: {MOVE}$"):
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.menu_owner, SESSION)
        self.assertEqual(sidebar.probes, [(0, 100)])
        self.assertEqual(sidebar.activated, [])

    def test_observed_neighboring_popover_blocks_retry_after_all_offsets_miss(self):
        sidebar = Sidebar(MOVE, menu_name="", target_top=140)
        with self.assertRaisesRegex(AssertionError, "^Move Under… context menu opened outside the target row$"):
            sidebar.run_leg(MOVE)
        self.assertEqual([dy for dy, _ in sidebar.probes], list(OFFSETS))
        self.assertEqual(sidebar.dismissed, [NEIGHBOR] * len(OFFSETS))
        self.assertEqual(sidebar.activated, [])

    def test_open_menu_missing_close_session_is_fatal_even_with_move_under(self):
        sidebar = Sidebar(MOVE, close_session=False)
        with self.assertRaisesRegex(AssertionError, "^missing real GUI button: Close Session$"):
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.probes, [(0, 100), (8, 100)])
        self.assertEqual(sidebar.dismissed, [NEIGHBOR])
        self.assertEqual(sidebar.menu_owner, SESSION)
        self.assertEqual(sidebar.activated, [])


if __name__ == "__main__":
    unittest.main()
