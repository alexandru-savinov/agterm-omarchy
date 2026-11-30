#!/usr/bin/env python3
"""Exercise the Bash and zsh presets with an argv-recording agtermctl stub."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

RECIPE = Path(__file__).with_name("presets.sh")
SOCKET = "/fixture/preset socket"
ORIGIN = "caller-session"
WINDOW = "caller-window"
STUB = """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

log = Path(os.environ["PRESET_ARGV"])
argv = sys.argv[1:]
with log.open("a") as stream:
    stream.write(json.dumps(argv) + "\\n")
if argv[:2] == ["session", "new"]:
    name = argv[argv.index("--name") + 1]
    if name == os.environ.get("FAIL_NAME"):
        sys.exit(7)
    print("new-" + str(len(log.read_text().splitlines())))
"""


def call(*argv):
    return [*argv, "--window", WINDOW, "--socket", SOCKET]


def new(cwd, name, command):
    return call("session", "new", "--before", ORIGIN, "--cwd", str(cwd), "--name", name,
                "--no-select", "--command", command)


def editor(cwd, command, number=1):
    session = f"new-{number}"
    return [
        new(cwd, f"Editor · {cwd.name}", command),
        call("session", "split", "on", "--axis", "horizontal", "--target", session),
        call("session", "focus", "primary", "--target", session),
    ]


def select(number=1):
    return call("session", "select", "--target", f"new-{number}")


class PresetsTest(unittest.TestCase):
    maxDiff = None

    def check_preset(self, args, expected, status=0, projects=True, **overrides):
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp).resolve()
                cwd = base / "project space"
                cwd.mkdir()
                stub = base / "agtermctl stub"
                stub.write_text(STUB, encoding="utf-8")
                stub.chmod(0o755)
                # Any accidental bare agtermctl must also reach a stub.
                (base / "agtermctl").symlink_to(stub)
                log = base / "argv"
                env = {
                    "PATH": f"{base}{os.pathsep}{os.environ['PATH']}",
                    "HOME": str(base),
                    "AGTERMCTL": str(stub),
                    "AGTERM_SESSION_ID": ORIGIN,
                    "AGTERM_WORKSPACE_ID": "stale-spawn-workspace",
                    "AGTERM_WINDOW_ID": WINDOW,
                    "AGTERM_SOCKET": SOCKET,
                    "EDITOR": "my-editor --inline",
                    "PRESET_ARGV": str(log),
                    **overrides,
                }
                if projects:
                    (cwd / "a folder").mkdir()
                    (cwd / "b project").mkdir()
                (cwd / ".hidden").mkdir()
                (cwd / "file").touch()
                binary = shutil.which(shell)
                self.assertIsNotNone(binary, f"{shell} is required")
                startup = ["--noprofile", "--norc"] if shell == "bash" else ["-f"]
                result = subprocess.run(
                    [binary, *startup, "-eu", "-c", '. "$1"; shift; "$@"', shell, str(RECIPE), *args],
                    check=False, cwd=cwd, env=env, text=True, capture_output=True, timeout=15,
                )
                self.assertEqual(result.returncode, status, result.stderr)
                actual = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
                self.assertEqual(actual, expected(cwd))

    def test_tdl_editor_shell_and_two_agents(self):
        def expected(cwd):
            return [
                *editor(cwd, "bash -c 'my-editor --inline .'"),
                new(cwd, "Agent 1 · project space", "bash -c 'opencode --auto'"),
                new(cwd, "Agent 2 · project space",
                    r"""bash -c 'printf "'\\'033[2J'\\'033[3J'\\'033[H" && exec claude --permission-mode auto'"""),
                select(),
            ]
        self.check_preset(["agterm_tdl", "c", "cx"], expected)

    def test_tds_editor_shell_diff_and_opencode(self):
        self.check_preset(["agterm_tds"], lambda cwd: [
            *editor(cwd, "bash -c 'nvim .'"),
            new(cwd, "Diff · project space", "bash -c 'hunk diff --watch'"),
            new(cwd, "OpenCode · project space", "bash -c 'opencode'"),
            select(),
        ])

    def test_tdlm_uses_each_visible_subdirectory(self):
        def expected(cwd):
            first, second = cwd / "a folder", cwd / "b project"
            return [
                *editor(first, "bash -c 'my-editor --inline .'"),
                new(first, "Agent 1 · a folder", "bash -c 'omarchy-agent --inline'"),
                *editor(second, "bash -c 'my-editor --inline .'", number=5),
                new(second, "Agent 1 · b project", "bash -c 'omarchy-agent --inline'"),
                select(),
            ]
        self.check_preset(["agterm_tdlm", "a"], expected)

    def test_tdlm_empty_parent(self):
        self.check_preset(["agterm_tdlm", "c"], lambda _: [], projects=False)

    def test_tsl_repeats_shortcut_with_args(self):
        self.check_preset(["agterm_tsl", "3", "cy", "--model", "my model"], lambda cwd: [
            *[
                new(cwd, f"Agent {i} · project space",
                    r"bash -c 'codex --approve-for-me '\''--model'\'' '\''my model'\'''")
                for i in range(1, 4)
            ],
            select(),
        ])

    def test_tsl_accepts_a_single_command_line(self):
        self.check_preset(["agterm_tsl", "1", "printf x | cat"], lambda cwd: [
            new(cwd, "Agent 1 · project space", "bash -c 'printf x | cat'"),
            select(),
        ])

    def test_missing_context_and_invalid_count_do_not_call_cli(self):
        self.check_preset(["agterm_tdl", "c"], lambda _: [], status=1, AGTERM_SOCKET="")
        self.check_preset(["agterm_tdl", "c"], lambda _: [], status=1, AGTERM_SESSION_ID="active")
        self.check_preset(["agterm_tsl", "42949672960000000000", "c"], lambda _: [], status=2)

    def test_cli_error_stops_the_preset(self):
        self.check_preset(["agterm_tds"], lambda cwd: [
            *editor(cwd, "bash -c 'nvim .'"),
            new(cwd, "Diff · project space", "bash -c 'hunk diff --watch'"),
        ], status=7, FAIL_NAME="Diff · project space")


if __name__ == "__main__":
    unittest.main()
