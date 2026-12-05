"""Check hook activation against isolated profiles and fixture agent executables."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib

from replay import CTL, run, snapshot

AGENTS = {
    "claude": "claude-hooks",
    "codex": "codex-hooks",
    "pi": "pi-hooks",
    "opencode": "opencode-plugin",
}


def write(path, contents, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)
    path.chmod(mode)
    return path


def verify_codex_session_start(hooks, root, env):
    command = hooks["SessionStart"][-1]["hooks"][0]["command"]
    recorded = root / "codex-status-args"
    recorder = write(root / "status-recorder", '#!/bin/sh\nprintf "%s\\n" "$@" > "$STATUS_ARGS"\n', 0o755)
    process = run(
        "/bin/sh", "-c", command,
        input=json.dumps({"hook_event_name": "SessionStart", "transcript_path": str(root / "transcript.jsonl")}),
        env=dict(env, AGTERM_SESSION_ID="fixture", AGTERMCTL=str(recorder), STATUS_ARGS=str(recorded),
                 AGTERM_CODEX_WATCH_FILE=str(root / "codex-watch")),
    )
    assert (process.stdout, process.stderr) == ("", ""), process
    assert recorded.read_text().splitlines() == [
        "session", "status", "idle", "--target", "fixture", "--socket", env["AGTERM_SOCKET"]
    ]


def check(ctl, root):
    home = root / "home"
    home.mkdir()
    bin_dir = root / "bin"
    bin_dir.mkdir()
    shell = write(root / "login-shell", '#!/bin/sh\nexec /bin/sh -c "$2"\n', 0o755)
    env = {
        "HOME": str(home), "PATH": f"{bin_dir}:/usr/bin:/bin", "SHELL": str(shell),
        "AGTERM_SOCKET": str(root / "missing.sock"),
        "AGTERM_CONTROL_SOCKET": str(root / "missing.sock"),
        "AGTERM_STATE_DIR": str(root / "state"),
        "CLAUDE_CONFIG_DIR": str(home / "Claude Profile"),
        "CODEX_HOME": str(home / "Codex Profile"),
        "PI_CODING_AGENT_DIR": str(home / "Pi Profile"),
        "OPENCODE_CONFIG_DIR": str(home / "OpenCode Profile"),
    }
    if "AGTERM_RESOURCE_ROOT" in os.environ:
        env["AGTERM_RESOURCE_ROOT"] = os.environ["AGTERM_RESOURCE_ROOT"]

    def cli(*args):
        return run(str(ctl), "integration", *args, env=env).stdout

    def status():
        items = json.loads(cli("status", "--json"))["items"]
        return {item["kind"]: item for item in items}

    install = ("install", "hooks")
    uninstall = ("uninstall", "hooks")
    startup_probe = write(root / "startup-probe", '#!/bin/sh\ntouch "$HOME/startup-ran"\nexit 1\n', 0o755)
    temporary = root / "probe-temp"
    temporary.mkdir()
    before_temp = temporary.stat().st_mtime_ns
    preview_env = dict(env, SHELL=str(startup_probe), TMPDIR=str(temporary))
    run(str(ctl), "integration", *install, "--only", "opencode", "--dry-run", env=preview_env)
    assert not (home / "startup-ran").exists(), "dry-run executed shell startup"
    assert temporary.stat().st_mtime_ns == before_temp, "dry-run wrote a temporary file"
    preview_agent = write(bin_dir / "opencode", '#!/bin/sh\ntouch "$HOME/probe-ran"\necho 2.1.0\n', 0o755)
    run(str(ctl), "integration", *install, "--only", "opencode", "--dry-run", "--opencode-version", "v2", env=preview_env)
    assert not (home / "probe-ran").exists(), "dry-run executed the agent version probe"
    assert not (home / "startup-ran").exists() and temporary.stat().st_mtime_ns == before_temp
    preview_agent.unlink()
    for agent in ("codex", "pi", "opencode", "claude"):
        assert f"{agent}: skipped: not installed" in cli(*install, "--only", agent)
    skipped = cli(*install)
    missing = status()
    for agent, kind in AGENTS.items():
        assert f"{agent}: skipped: not installed" in skipped
        item = missing[kind]
        assert item["agentInstalled"] is False and item["state"] == "not-installed", (agent, item)
    assert not snapshot(home), "missing agents caused HOME changes"

    for agent in AGENTS:
        write(bin_dir / agent, "#!/bin/sh\nprintf '2.1.0\\n'\n", 0o755)

    for agent, kind in AGENTS.items():
        item = status()[kind]
        assert item["agentInstalled"] is True and item["state"] == "not-installed", (agent, item)

    cli(*install, "--dry-run")
    assert not snapshot(home), "dry-run created a profile"
    expected_paths = {
        "claude": Path(env["CLAUDE_CONFIG_DIR"]) / "settings.json",
        "codex": Path(env["CODEX_HOME"]) / "config.toml",
        "pi": Path(env["PI_CODING_AGENT_DIR"]) / "extensions/agterm-status.ts",
        "opencode": Path(env["OPENCODE_CONFIG_DIR"]) / "plugins/agterm-v2/tui.js",
    }
    installed_plugins = {}
    for agent, path in expected_paths.items():
        output = cli(*install, "--only", agent)
        assert path.is_file(), (agent, path, output)
        installed = snapshot(home)
        cli(*install, "--only", agent)
        assert snapshot(home) == installed, f"{agent} reinstall changed HOME"
        if agent in ("pi", "opencode"):
            installed_plugins[agent] = path.read_text()
        cli(*uninstall, "--only", agent)
    assert not any(path.exists() for path in [home / ".bashrc", home / ".zshrc", home / ".codex",
                                              home / ".claude", home / ".pi", home / ".config/opencode"])

    settings, codex, pi, opencode = expected_paths.values()
    claude_original = '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"herdr hook claude stop"}]}]}}\n'
    codex_original = ('# keep my layout\nmodel = "fixture"\n\n[[hooks.Stop]]\n'
                      '[[hooks.Stop.hooks]]\ntype = "command"\ncommand = "fixture-audit"\n')
    pi_original = installed_plugins["pi"]
    opencode_original = installed_plugins["opencode"]
    originals = dict(zip(expected_paths.values(), (claude_original, codex_original, pi_original, opencode_original)))
    for path, contents in originals.items():
        write(path, contents)
        # The scoped lifecycle case above exercised removal after a fresh install. Here use separate
        # baselines for the existing-profile case.
        path.with_name(path.name + ".bak").unlink(missing_ok=True)
    foreign = [
        write(codex.with_name("hooks.json"), '{"hooks":{"Stop":[{"hooks":[{"command":"herdr-agent-state.sh"}]}]}}\n'),
        write(pi.with_name("herdr-agent-state.ts"), "// herdr Pi extension\n"),
        write(opencode.parent.parent / "herdr-agent-state.js", "// herdr OpenCode plugin\n"),
        write(home / ".bashrc", "# user startup\n"),
    ]
    foreign_bytes = {path: path.read_bytes() for path in foreign}

    cli(*install)
    current = status()
    for agent, kind in AGENTS.items():
        assert current[kind]["state"] == "installed", (agent, current[kind])
    for path, contents in originals.items():
        backup = path.with_name(path.name + ".bak")
        if path in (pi, opencode):
            assert not backup.exists(), backup
            continue
        assert backup.read_text() == contents, backup
        assert backup.stat().st_mode & 0o777 == 0o600, backup
    hooks = tomllib.loads(codex.read_text())["hooks"]
    assert hooks["Stop"][0]["hooks"][0]["command"] == "fixture-audit"
    assert "agterm-codex-status.sh" in hooks["Stop"][1]["hooks"][0]["command"]
    verify_codex_session_start(hooks, root, env)
    assert "herdr hook claude stop" in settings.read_text()
    installed = snapshot(home)
    cli(*install)
    assert snapshot(home) == installed, "second all-agent install changed HOME"

    # Preserve changes made after install, including Codex's trust-state tables.
    with codex.open("a") as handle:
        handle.write('\n[hooks.state.fixture]\ntrusted_hash = "abc"\n')
    for agent in AGENTS:
        cli(*uninstall, "--only", agent)
        disabled = snapshot(home)
        cli(*uninstall, "--only", agent)
        assert snapshot(home) == disabled, f"{agent} second uninstall changed HOME"
    assert json.loads(settings.read_text()) == json.loads(claude_original)
    assert tomllib.loads(codex.read_text())["hooks"]["state"]["fixture"]["trusted_hash"] == "abc"
    assert codex.read_text().startswith(codex_original)
    assert "agterm-codex-status.sh" not in codex.read_text()
    assert not pi.exists() and not opencode.exists()
    assert {path: path.read_bytes() for path in foreign} == foreign_bytes
    for path, contents in originals.items():
        assert path.with_name(path.name + ".bak").read_text() == contents, path

    legacy = codex_original + (
        "\n# >>> agterm agent-status >>>\n[[hooks.SessionStart]]\n[[hooks.SessionStart.hooks]]\n"
        'type = "command"\ncommand = "\'{}\' idle"\n\n'
        '[hooks.state.fixture]\ntrusted_hash = "abc"\n# <<< agterm agent-status <<<\n'
    ).format(home / ".config/agterm/agent-status/agterm-agent-status.sh")
    write(codex, legacy)
    cli(*install, "--only", "codex")
    assert "agterm-codex-status.sh" in codex.read_text()
    assert "[hooks.state.fixture]" in codex.read_text()
    cli(*uninstall, "--only", "codex")
    assert "agterm-codex-status.sh" not in codex.read_text()
    assert codex.with_name("config.toml.bak").read_text() == codex_original

    write(bin_dir / "opencode", "#!/bin/sh\nprintf '1.2.3\\n'\n", 0o755)
    cli(*install, "--only", "opencode")
    v1 = Path(env["OPENCODE_CONFIG_DIR"]) / "plugins/agterm-status.js"
    assert v1.read_text().startswith("// agterm-opencode-status-plugin")
    # Uninstall must clean up both managed versions, including after a version upgrade.
    write(bin_dir / "opencode", "#!/bin/sh\nprintf '2.1.0\\n'\n", 0o755)
    cli(*install, "--only", "opencode")
    cli(*uninstall, "--only", "opencode")
    assert not v1.exists() and not opencode.exists()

    # A same-named plugin without the ownership sentinel is protected on both paths.
    user_extension = "// user-owned extension\nconst note = '// agterm-pi-status-extension';\n"
    write(pi, user_extension)
    result = subprocess.run([str(ctl), "integration", *install, "--only", "pi"],
                            env=env, text=True, capture_output=True, timeout=15)
    assert result.returncode == 2, result
    cli(*uninstall, "--only", "pi")
    assert pi.read_text() == user_extension
    for path, original in ((pi, pi_original), (opencode, opencode_original)):
        agent = "pi" if path == pi else "opencode"
        edited = original + "\n// keep this custom code\n"
        write(path, edited)
        before = snapshot(home)
        for command in (install, uninstall):
            result = subprocess.run([str(ctl), "integration", *command, "--only", agent],
                                    env=env, text=True, capture_output=True, timeout=15)
            assert result.returncode == 2, result
            assert snapshot(home) == before
    print("OK: all four agents, lazy profiles, scoped commands, backups, coexistence and both OpenCode versions, and installed Codex SessionStart")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ctl", type=Path, default=Path(CTL))
    parser.add_argument("--fixture-launcher", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="agterm-agent-hooks-") as temp:
        root = Path(temp)
        ctl = args.ctl.resolve()
        if args.fixture_launcher:
            destination = root / "prefix/lib/agterm/bin/agtermctl"
            write(destination.with_name("agterm-agent-status"), "#!/bin/sh\nexit 0\n", 0o755)
            shutil.copy2(ctl, destination)
            ctl = destination
        check(ctl, root)


if __name__ == "__main__":
    main()
