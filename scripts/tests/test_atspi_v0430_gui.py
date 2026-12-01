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
MENU_NOT_OPENED = "GUI acceptance context menu never opened after the bounded click probes"


def load_menu_legs(namespace):
    gui = ast.parse(GUI_SOURCE.read_text())
    smoke_source = TESTS / "atspi_smoke.py"
    smoke = ast.parse(smoke_source.read_text())
    helpers = [node for node in smoke.body if isinstance(node, ast.FunctionDef)
               and node.name in {"wait_for", "poll", "right_click"}]
    helpers += [node for node in smoke.body if isinstance(node, ast.Assign)
                and any(isinstance(target, ast.Name) and target.id == "ABSOLUTE_DYS" for target in node.targets)]
    exec(compile(ast.Module(body=helpers, type_ignores=[]), str(smoke_source), "exec"), namespace)

    helpers = [node for node in gui.body if isinstance(node, ast.FunctionDef)
               and node.name == "open_session_menu"]
    scenario = next(node for node in gui.body if isinstance(node, ast.FunctionDef)
                    and node.name == "verify_v0430_gui")
    helpers += [node for node in scenario.body if isinstance(node, ast.FunctionDef)
                and node.name in {"button", "activate_session_menu_item"}]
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


class Sidebar:
    def __init__(self, menu_item, *, opens=True):
        self.menu_item = menu_item
        self.opens = opens
        self.clock = 0.0
        self.samples = 0
        self.probes = []
        self.dismissed = []
        self.activated = []
        self.selected = SESSION
        self.menu_owner = None
        self.row = SimpleNamespace(get_component_iface=lambda: SimpleNamespace(get_extents=self.bounds))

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
            self.menu_owner = self.selected = SESSION if 108 <= pointer_y < 122 else NEIGHBOR

    def escape(self, pid):
        self.dismissed.append(self.menu_owner)
        self.menu_owner = None

    def collect(self, app, name):
        if self.menu_owner == SESSION and name == self.menu_item:
            return [SimpleNamespace(get_role_name=lambda: "push button", name=name)]
        return []

    def activate(self, button):
        self.activated.append(button.name)

    def sleep(self, seconds):
        self.clock += seconds

    def run_leg(self, action):
        namespace = dict(
            app=object(), process=SimpleNamespace(pid=42), identity="fixture-session",
            request=Mock(), row=lambda identity: {"parent": self.activated},
            Atspi=SimpleNamespace(CoordType=SimpleNamespace(WINDOW="window")),
            time=SimpleNamespace(monotonic=lambda: self.clock, sleep=self.sleep),
            sidebar_session_row=lambda app, name: self.row if name == SESSION else None,
            actionable=lambda app, name: self.menu_owner is not None and name == "Close Session",
            row_selected=lambda app, name: self.selected == name,
            mouse_click=self.click, press_escape=self.escape, collect=self.collect, activate=self.activate,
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

    def test_convert_to_companion_recovers_from_neighboring_menu(self):
        self.assert_recovers_from_neighboring_menu(CONVERT)

    def test_move_under_recovers_from_neighboring_menu(self):
        self.assert_recovers_from_neighboring_menu(MOVE)

    def test_menu_that_never_opens_reports_exhausted_probes(self):
        sidebar = Sidebar(MOVE, opens=False)
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertEqual(str(error.exception), MENU_NOT_OPENED)
        self.assertEqual([dy for dy, _ in sidebar.probes], list(OFFSETS))
        self.assertEqual(sidebar.activated, [])

    def test_open_menu_missing_move_under_reports_the_missing_button(self):
        sidebar = Sidebar(menu_item=None)
        with self.assertRaises(AssertionError) as error:
            sidebar.run_leg(MOVE)
        self.assertEqual(sidebar.menu_owner, SESSION)
        self.assertEqual(str(error.exception), f"missing real GUI button: {MOVE}")
        self.assertEqual(sidebar.activated, [])


if __name__ == "__main__":
    unittest.main()
