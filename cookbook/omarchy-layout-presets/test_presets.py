#!/usr/bin/env python3
"""Exercise the Bash and zsh presets with an argv-recording agtermctl stub."""

import json
import os
import shlex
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
elif "--target" in argv:
    target = argv[argv.index("--target") + 1]
    if argv[1] == os.environ.get("FAIL_ACTION") and target == "new-1":
        print(os.environ.get("FAIL_MESSAGE", "error: fixture failure"), file=sys.stderr)
        sys.exit(int(os.environ.get("FAIL_STATUS", "7")))
    if argv[1] == "select" and target == os.environ["AGTERM_SESSION_ID"] and os.environ.get("FAIL_RESELECT"):
        print("error: could not restore selection", file=sys.stderr)
        sys.exit(9)
    print("ok")
"""


def call(*argv):
    return [*argv, "--window", WINDOW, "--socket", SOCKET]


def new(cwd, name, command):
    return call("session", "new", "--before", ORIGIN, "--cwd", str(cwd), "--name", name,
                "--command", command)


def editor(cwd, command, number=1):
    session = f"new-{number}"
    return [
        new(cwd, f"Editor · {cwd.name}", command),
        call("session", "split", "on", "--axis", "horizontal", "--target", session),
        call("session", "focus", "primary", "--target", session),
    ]


def select(number=1):
    return call("session", "select", "--target", f"new-{number}")


RESELECT = call("session", "select", "--target", ORIGIN)


class PresetsTest(unittest.TestCase):
    maxDiff = None

    def check_preset(self, args, expected, status=0, projects=True, *, project_name="project space",
                     extra_project=None, noglob=False, execute=False, stderr=None, **overrides):
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp).resolve()
                cwd = base / project_name
                cwd.mkdir()
                if project_name != "project space":
                    # A sanitized cwd would name an existing but different directory.
                    (base / "project space").mkdir()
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
                if extra_project is not None:
                    (cwd / extra_project).mkdir()
                (cwd / ".hidden").mkdir()
                (cwd / "file").touch()
                binary = shutil.which(shell)
                self.assertIsNotNone(binary, f"{shell} is required")
                startup = ["--noprofile", "--norc"] if shell == "bash" else ["-f"]
                script = '. "$1"; shift; "$@"'
                if noglob:
                    if shell == "bash":
                        script = f'set -f; shopt -s failglob dotglob nullglob; {script}; '
                        script += '[[ -o noglob ]] && shopt -q failglob dotglob nullglob'
                    else:
                        script = f'setopt noglob cshnullglob nomatch globdots; {script}; '
                        script += '[[ -o noglob && -o cshnullglob && -o nomatch && -o globdots ]]'
                if execute:
                    executable = cwd / args[3]
                    executable.write_text('#!/bin/sh\nprintf "%s\\n" "$#" "$@"\n', encoding="utf-8")
                    executable.chmod(0o755)
                result = subprocess.run(
                    [binary, *startup, "-eu", "-c", script, shell, str(RECIPE), *args],
                    check=False, cwd=cwd, env=env, text=True, capture_output=True, timeout=15,
                )
                self.assertEqual(result.returncode, status, result.stderr)
                if stderr is not None:
                    self.assertEqual(result.stderr, stderr)
                actual = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
                self.assertEqual(actual, expected(cwd))
                if execute:
                    command = actual[0][actual[0].index("--command") + 1]
                    launch = subprocess.run(shlex.split(command), check=True, cwd=cwd, env=env, text=True,
                                            capture_output=True, timeout=15)
                    self.assertEqual(launch.stdout.splitlines(), [str(len(args[4:])), *args[4:]])

    def test_tdl_editor_shell_and_two_agents(self):
        def expected(cwd):
            return [
                *editor(cwd, "bash -c 'my-editor --inline .'"),
                new(cwd, "Agent 1 · project space", "bash -c 'opencode --auto'"),
                new(cwd, "Agent 2 · project space",
                    r"""bash -c 'printf "'\\'033[2J'\\'033[3J'\\'033[H" && exec claude --permission-mode auto'"""),
                select(),
            ]
        self.check_preset(["agterm_tdl", "c", "cx"], expected, stderr="")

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
        for noglob in (False, True):
            with self.subTest(noglob=noglob):
                self.check_preset(["agterm_tdlm", "a"], expected, noglob=noglob)

    def test_tdlm_empty_parent(self):
        self.check_preset(["agterm_tdlm", "c"], lambda _: [], projects=False)
        self.check_preset(["agterm_tdlm", "c"], lambda _: [], projects=False, noglob=True, stderr="")

    def test_tdlm_rejects_invalid_child_before_creating_any_rows(self):
        self.check_preset(["agterm_tdlm", "c"], lambda _: [], status=2, extra_project="z\nproject")

    def test_rejects_project_cwd_that_agterm_would_sanitize(self):
        for args, character in ((["agterm_tdl", "c"], "\t"), (["agterm_tds"], "\n"),
                                (["agterm_tsl", "1", "cy"], "\x7f")):
            with self.subTest(preset=args[0], character=repr(character)):
                self.check_preset(args, lambda _: [], status=2, project_name=f"project{character} space")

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

    def test_tsl_accepts_literal_executable_with_or_without_arguments(self):
        self.check_preset(["agterm_tsl", "1", "--", "./my executable"], lambda cwd: [
            new(cwd, "Agent 1 · project space", r"bash -c 'exec -- '\''./my executable'\'''"),
            select(),
        ], execute=True)
        self.check_preset(["agterm_tsl", "1", "--", "./my executable", "arg space"], lambda cwd: [
            new(cwd, "Agent 1 · project space", r"bash -c 'exec -- '\''./my executable'\'' '\''arg space'\'''"),
            select(),
        ], execute=True)

    def test_tsl_rejects_literal_mode_without_an_executable(self):
        for args in (["agterm_tsl", "1", "--"], ["agterm_tsl", "1", "--", ""]):
            self.check_preset(args, lambda _: [], status=2)

    def test_missing_context_and_invalid_count_do_not_call_cli(self):
        self.check_preset(["agterm_tdl", "c"], lambda _: [], status=1, AGTERM_SOCKET="")
        self.check_preset(["agterm_tdl", "c"], lambda _: [], status=1, AGTERM_SESSION_ID="active")
        self.check_preset(["agterm_tsl", "42949672960000000000", "c"], lambda _: [], status=2)

    def test_creation_failure_stops_tds_and_reselects_caller(self):
        self.check_preset(["agterm_tds"], lambda cwd: [
            *editor(cwd, "bash -c 'nvim .'"),
            new(cwd, "Diff · project space", "bash -c 'hunk diff --watch'"),
            RESELECT,
        ], status=7, FAIL_NAME="Diff · project space")

    def test_partial_tsl_failure_reselects_caller(self):
        self.check_preset(["agterm_tsl", "4", "cy"], lambda cwd: [
            *[new(cwd, f"Agent {i} · project space", "bash -c 'codex --approve-for-me'") for i in range(1, 4)],
            RESELECT,
        ], status=7, FAIL_NAME="Agent 3 · project space")

    def test_tdl_control_failures_keep_the_original_status(self):
        def layout(cwd):
            return [
                *editor(cwd, "bash -c 'my-editor --inline .'"),
                new(cwd, "Agent 1 · project space", "bash -c 'opencode --auto'"),
                select(),
            ]
        for action, call_count in (("split", 2), ("focus", 3), ("select", 5)):
            with self.subTest(action=action):
                self.check_preset(
                    ["agterm_tdl", "c"], lambda cwd, call_count=call_count: [*layout(cwd)[:call_count], RESELECT],
                    status=7, stderr="error: fixture failure\n", FAIL_ACTION=action, FAIL_RESELECT="1",
                )

    def test_editor_closing_before_split_warns_and_still_opens_agents(self):
        self.check_preset(["agterm_tdl", "c"], lambda cwd: [
            *editor(cwd, "bash -c 'my-editor --inline .'")[:2],
            new(cwd, "Agent 1 · project space", "bash -c 'opencode --auto'"),
            RESELECT,
        ], stderr="Session new-1 closed before the preset could split it.\n",
            FAIL_ACTION="split", FAIL_MESSAGE="error: no such session: new-1", FAIL_STATUS="1")

    def test_first_agent_closing_before_select_warns_and_reselects_caller(self):
        self.check_preset(["agterm_tsl", "2", "cy"], lambda cwd: [
            *[new(cwd, f"Agent {i} · project space", "bash -c 'codex --approve-for-me'") for i in (1, 2)],
            select(),
            RESELECT,
        ], stderr="Session new-1 closed before the preset could select it.\n",
            FAIL_ACTION="select", FAIL_MESSAGE="error: no such session: new-1", FAIL_STATUS="1")


if __name__ == "__main__":
    unittest.main()
