"""Run the GL fallback harness's environment and launch plumbing without GTK or an app."""

import importlib.util
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("atspi_gl_fallback", ROOT / "agterm-linux/tests/atspi_gl_fallback.py")
fallback = importlib.util.module_from_spec(SPEC)
with patch.dict(sys.modules, {
    "atspi_launcher_environment": SimpleNamespace(make_debug_payload=None),
    "atspi_smoke": SimpleNamespace(Atspi=SimpleNamespace(CoordType=SimpleNamespace(WINDOW=object())),
                                   BIN=None, app_stderr_sink=None, control_json=None, find_app=None,
                                   named_prefix=None, stop=None, wait_for=None, window_list=None, window_sessions=None),
}):
    SPEC.loader.exec_module(fallback)


class GLFallbackHarnessTests(unittest.TestCase):
    def test_fallback_notice_requires_positive_bounds(self):
        bounds = SimpleNamespace(width=0, height=24)
        component = Mock()
        component.get_extents.return_value = bounds
        notice = SimpleNamespace(get_component_iface=lambda: component)
        with (
            patch.object(fallback, "find_app", return_value=object()),
            patch.object(fallback, "named_prefix", return_value=notice),
        ):
            self.assertIsNone(fallback.fallback_notice_bounds(42))
            bounds.width, bounds.height = 240, 0
            self.assertIsNone(fallback.fallback_notice_bounds(42))
            bounds.height = 24
            self.assertIs(fallback.fallback_notice_bounds(42), bounds)
            component.get_extents.assert_called_with(fallback.Atspi.CoordType.WINDOW)

    def test_snapshot_allocation_warning_fails_recovery(self):
        warning = "Gtk-WARNING **: Trying to snapshot AdwToastWidget 0x1 without a current allocation"
        with self.assertRaisesRegex(AssertionError, "without a current allocation"):
            fallback.assert_no_snapshot_allocation_warnings([fallback.RELAUNCH_LINE, warning])
        fallback.assert_no_snapshot_allocation_warnings([fallback.RELAUNCH_LINE])

    def test_legs_do_not_inherit_driver_or_injection_settings(self):
        parent = {
            "LIBGL_ALWAYS_SOFTWARE": "1",
            fallback.GUARD: "1",
            "AGTERM_DISABLE_GL_FALLBACK": "1",
            "AGTERM_DISABLE_EGL_COMPAT": "1",
            "LD_PRELOAD": "outer.so",
            "AGTERM_ORIG_LD_PRELOAD": "",
            "AGTERM_ATSPI_SURFACE_FAILURE": "gl-context:main",
            "WAYLAND_SOCKET": "3",
            "WAYLAND_DISPLAY": "wayland-0",
        }
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            leg = fallback.leg_env(parent, state, AGTERM_ATSPI_SURFACE_FAILURE="gl-context:quick")
            self.assertEqual(leg, {
                "WAYLAND_DISPLAY": "wayland-0",
                "AGTERM_STATE_DIR": str(state),
                "AGTERM_CONTROL_SOCKET": str(state / "agterm.sock"),
                "AGTERM_ATSPI_SURFACE_FAILURE": "gl-context:quick",
            })

    def test_launch_passes_working_directory_and_inherited_fd_to_the_fixture(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(fallback.os.environ, {}, clear=True):
            artifacts = Path(directory)
            path = artifacts / "recover.stderr"
            path.write_text("earlier launch\n")
            process = Mock()
            with patch.object(fallback.subprocess, "Popen", return_value=process) as launch:
                child, log = fallback.start({}, "/fixture", "recover", artifacts,
                                            arguments=("--working-directory=/fixture-dir",), pass_fds=(17,))
                with path.open("a") as stderr:
                    stderr.write("this launch\n")
            self.assertIs(child, process)
            self.assertEqual(launch.call_args.args[0], ["/fixture", "--working-directory=/fixture-dir"])
            self.assertEqual(launch.call_args.kwargs["pass_fds"], (17,))
            self.assertEqual(log(), ["this launch"])


if __name__ == "__main__":
    unittest.main()
