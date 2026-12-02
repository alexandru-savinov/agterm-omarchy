#!/usr/bin/env python3
"""default-renderer.py verdict: every scenario row present and exactly PASS, mutation none, other rows ignored.

Run by the default-renderer job only; the name keeps it out of the source job's test_*.py loop."""

import contextlib
import importlib.util
import io
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("default_renderer", Path(__file__).resolve().parent / "default-renderer.py")
scenario = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(scenario)


class DefaultRendererTests(unittest.TestCase):
    def default_renderer(self, environ):
        runner = scenario.Scenario(SimpleNamespace(mutation="none"))
        runner.app = SimpleNamespace(pid=123)
        with patch.object(runner, "running_is", return_value="test-binary"), \
                patch.object(Path, "read_bytes", return_value=environ), \
                patch.object(Path, "read_text", return_value=""):
            return runner.default_renderer("to")

    def test_guard_must_be_absent_even_without_a_mesa_override(self):
        for value in (b"1", b"", b"0"):
            with self.subTest(value=value), self.assertRaisesRegex(scenario.Failed, "AGTERM_GL_SOFTWARE_FALLBACK"):
                self.default_renderer(b"PATH=/usr/bin\0AGTERM_GL_SOFTWARE_FALLBACK=" + value + b"\0")

    def test_reports_absent_guard(self):
        self.assertIn("AGTERM_GL_SOFTWARE_FALLBACK=unset", self.default_renderer(b"PATH=/usr/bin\0"))


class VerdictTests(unittest.TestCase):
    def verdict(self, lines):
        with contextlib.redirect_stdout(io.StringIO()):
            return scenario.verdict("".join(f"{line}\n" for line in lines))

    def test_all_pass_with_evidence_rows(self):
        rows = ["mutation\tINFO none", "fresh_gl_renderer\tINFO llvmpipe"]
        self.assertEqual(self.verdict(rows + [f"{name}\tPASS x" for name in scenario.SCENARIO_ROWS]), 0)

    def test_one_fail(self):
        rows = ["mutation\tINFO none"] + [f"{name}\tPASS" for name in scenario.SCENARIO_ROWS]
        rows[4] = f"{scenario.SCENARIO_ROWS[3]}\tFAIL colours=1"
        self.assertEqual(self.verdict(rows), 1)

    def test_missing_row(self):
        self.assertEqual(self.verdict(["mutation\tINFO none"] + [f"{name}\tPASS" for name in scenario.SCENARIO_ROWS[:-1]]), 1)

    def test_any_failed_copy_fails(self):
        rows = ["mutation\tINFO none"] + [f"{name}\tPASS" for name in scenario.SCENARIO_ROWS]
        rows.append(f"{scenario.FRESH_ROWS[0]}\tFAIL late")
        self.assertEqual(self.verdict(rows), 1)

    def test_mutation_never_passes(self):
        passing = [f"{name}\tPASS" for name in scenario.SCENARIO_ROWS]
        for mutation in ([], ["mutation\tINFO wrong-marker"], ["mutation\tINFO none", "mutation\tINFO none"]):
            self.assertEqual(self.verdict(mutation + passing), 1, mutation)

    def test_pass_token_is_exact(self):
        rows = ["mutation\tINFO none"] + [f"{name}\tPASS" for name in scenario.SCENARIO_ROWS]
        rows[1] = f"{scenario.SCENARIO_ROWS[0]}\tPASSED-ish"
        self.assertEqual(self.verdict(rows), 1)

    def test_no_rows(self):
        self.assertEqual(self.verdict([]), 1)


if __name__ == "__main__":
    unittest.main()
