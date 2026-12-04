"""A GL context failure on the default renderer relaunches agterm once in Mesa software rendering."""

import json
import os
from pathlib import Path
import shlex
import signal
import socket
import subprocess
import tempfile

from atspi_launcher_environment import make_debug_payload
from atspi_smoke import (Atspi, BIN, app_stderr_sink, control_json, find_app, named_prefix, stop, wait_for,
                         window_list, window_sessions)

NOTICE = "OpenGL failed with the default renderer, so agterm restarted with software rendering."
OVERLAY = "Terminal rendering needs OpenGL."
RELAUNCH_LINE = "agterm: GL context failed with the default renderer; restarting once with LIBGL_ALWAYS_SOFTWARE=1"
GUARD = "AGTERM_GL_SOFTWARE_FALLBACK"
STOP_AT_PROBE = "AGTERM_ATSPI_STOP_STARTUP_GL"
ACTIVATION_TOKENS = {"XDG_ACTIVATION_TOKEN": "agterm-test=activation",
                     "DESKTOP_STARTUP_ID": "agterm-test-startup_TIME0"}
EGL_RETRY = "agterm: GTK EGL compatibility retry matched "
PROBE = r'''
import json,os,pathlib,sys
names=("LIBGL_ALWAYS_SOFTWARE","AGTERM_GL_SOFTWARE_FALLBACK")
pathlib.Path(sys.argv[1]).write_text(json.dumps({n:os.environ.get(n) for n in names}))
'''


def proc_environ(pid):
    raw = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
    return dict(entry.decode(errors="replace").split("=", 1) for entry in raw if b"=" in entry)


def visible(pid, prefix):
    return named_prefix(find_app(pid), prefix) is not None


def fallback_notice_bounds(pid):
    notice = named_prefix(find_app(pid), NOTICE)
    component = notice.get_component_iface() if notice else None
    if component:
        bounds = component.get_extents(Atspi.CoordType.WINDOW)
        if bounds.width > 0 and bounds.height > 0:
            return bounds
    return None


def assert_no_snapshot_allocation_warnings(lines):
    warnings = [line for line in lines if "without a current allocation" in line]
    assert not warnings, f"GTK snapshot allocation warnings: {warnings}"


def start(env, binary, label, artifacts, arguments=(), pass_fds=()):
    """The runner's shared stderr log keeps its gates on this app; the returned reader sees only this launch."""
    shared = os.environ.get("AGTERM_UI_APP_STDERR")
    path = Path(shared) if shared else artifacts / f"{label}.stderr"
    offset = path.stat().st_size if path.exists() else 0
    sink = app_stderr_sink() if shared else open(path, "ab")
    try:
        process = subprocess.Popen([str(binary), *arguments], env=env, stdout=subprocess.DEVNULL,
                                   stderr=sink, pass_fds=pass_fds)
    finally:
        sink.close()
    return process, lambda: path.read_bytes()[offset:].decode(errors="replace").splitlines()


def leg_env(env, state, **extra):
    local = {key: value for key, value in env.items()
             if key not in ("LIBGL_ALWAYS_SOFTWARE", GUARD, "AGTERM_DISABLE_GL_FALLBACK", "AGTERM_DISABLE_EGL_COMPAT",
                            "LD_PRELOAD", "AGTERM_ATSPI_SURFACE_FAILURE", "WAYLAND_SOCKET", STOP_AT_PROBE,
                            *ACTIVATION_TOKENS)
             and not key.startswith("AGTERM_ORIG_")}
    (state / "settings.json").write_text(json.dumps({"restoreMode": "none", "closeGraceUndoEnabled": False}))
    local.update(AGTERM_STATE_DIR=str(state), AGTERM_CONTROL_SOCKET=str(state / "agterm.sock"), **extra)
    return local


def realized_session(env, window=None):
    try:
        window = window or next((w["id"] for w in window_list(env) if w["open"]), None)
        if window:
            return next((s for s in window_sessions(env, window) if s.get("realized")), None)
    except subprocess.CalledProcessError:
        pass  # The control listener may still be starting.
    return None


def owns_app_name(env):
    reply = subprocess.check_output([
        "dbus-send", "--session", "--print-reply", "--reply-timeout=2000",
        "--dest=org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus.NameHasOwner", "string:" + env["AGTERM_APP_ID"],
    ], env=env, text=True, timeout=3)
    return "boolean true" in reply


def stopped_at_probe(process):
    return os.waitid(os.P_PID, process.pid, os.WSTOPPED | os.WNOHANG | os.WNOWAIT) is not None


def check_egl_retry(lines, environment):
    retries = [line for line in lines if line.startswith(EGL_RETRY)]
    assert any(int(line.removeprefix(EGL_RETRY).split()[0]) > 0 for line in retries), lines
    assert GUARD not in environment and RELAUNCH_LINE not in lines, (environment.get(GUARD), lines)
    assert "LIBGL_ALWAYS_SOFTWARE" not in environment


def verify_egl_retry_without_software_relaunch(env, artifacts):
    from atspi_clipboard_osc52 import Gtk

    with tempfile.TemporaryDirectory(prefix="glfb-", dir="/tmp") as temporary:
        state = Path(temporary)
        # Link the production shim into a GTK-named fixture. The fixture recreates the original
        # unmasked GTK query and the zero-config response; Mesa supplies the real configs on retry.
        library = state / "libgtk-4.so.fixture"
        source = Path(__file__).resolve()
        subprocess.run([
            "cc", "-shared", "-fPIC", "-fvisibility=hidden", "-fno-optimize-sibling-calls",
            "-Wl,-z,defs", "-Wl,--wrap=dlsym", "-Depoxy_eglChooseConfig=fixture_compat_choose_config",
            "-o", str(library), str(source.parents[2] / "linux/egl-compat.c"),
            str(source.with_name("egl_zero_config_fixture.c")),
        ], check=True)
        gdk = ({"GDK_DEBUG": "gl-egl"} if (Gtk.get_major_version(), Gtk.get_minor_version()) < (4, 16)
               else {"GDK_DISABLE": "glx"})
        local = leg_env(env, state, LD_PRELOAD=str(library), **gdk)
        process, log = start(local, BIN, "egl-retry", artifacts)
        try:
            wait_for(lambda: realized_session(local), "desktop OpenGL pane never realized after the EGL retry")
            check_egl_retry(log(), proc_environ(process.pid))
            print("OK: GTK EGL config retry kept a working desktop-GL pane with zero software relaunches", flush=True)
        finally:
            stop(process)


def verify_warm_launch(env, launcher, window, state, artifacts):
    cwd = state / "warm-cwd"
    cwd.mkdir()
    # The Debug stop hook makes a probe observable even if the launcher would eventually forward.
    assert owns_app_name(env), "the primary must own the application name before the warm launch"
    warm, _ = start(env, launcher, "warm", artifacts, arguments=(str(cwd),))
    try:
        wait_for(lambda: warm.poll() is not None or stopped_at_probe(warm), "warm launcher did not return")
        assert warm.poll() == 0, "warm launcher entered the GL probe or failed to forward"
        assert [session["cwd"] for session in window_sessions(env, window)].count(str(cwd)) == 1
    finally:
        if warm.poll() is None:
            warm.send_signal(signal.SIGCONT)
        stop(warm)


def verify_recovers_through_launcher(env, artifacts):
    with tempfile.TemporaryDirectory(prefix="glfb-", dir="/tmp") as temporary:
        state = Path(temporary)
        payload = state / "payload"
        launcher = make_debug_payload(payload, env["AGTERM_GHOSTTY_RESOURCES"])
        (payload / "share/agterm/RENDERER").write_text("default\n")
        local = leg_env(env, state)
        seed, seed_log = start(local, launcher, "healthy-default", artifacts)
        try:
            wait_for(lambda: realized_session(local), "baseline default-renderer pane never realized")
            assert GUARD not in proc_environ(seed.pid), "healthy startup used the fallback"
            assert RELAUNCH_LINE not in seed_log(), "healthy startup attempted a fallback"
            original_ids = {w["id"] for w in window_list(local)}
        finally:
            stop(seed)
        config = state / "config"
        config.mkdir(exist_ok=True)
        hook = state / "launch.jsonl"
        starts = state / "hook-starts"
        (config / "hooks.conf").write_text(
            f"on app.launched echo start >> {shlex.quote(str(starts))}; cat >> {shlex.quote(str(hook))}\n")
        (state / "launch-cwd").mkdir()
        (state / "concurrent-cwd").mkdir()
        runtime = state / "runtime"
        runtime.mkdir(mode=0o700)
        local.update(XDG_RUNTIME_DIR=str(runtime), AGTERM_ATSPI_SURFACE_FAILURE="gl-version-hardware:main",
                     **{STOP_AT_PROBE: "1"})
        inherited = state / "inherited-fd"
        inherited.touch()
        with inherited.open() as handle:
            fd = handle.fileno()
            process, log = start(dict(local, **ACTIVATION_TOKENS), launcher, "recover", artifacts,
                                 arguments=("--working-directory=" + str(state / "launch-cwd"),), pass_fds=(fd,))
        concurrent = None
        try:
            wait_for(lambda: stopped_at_probe(process), "first launch did not stop within the renderer probe")
            concurrent, _ = start(local, launcher, "concurrent", artifacts,
                                  arguments=(str(state / "concurrent-cwd"),))
            wait_for(lambda: stopped_at_probe(concurrent), "second launch did not reach the probe during the first")
            assert not owns_app_name(local), "a probing process owns the D-Bus name before its possible re-exec"
            process.send_signal(signal.SIGCONT)
            wait_for(lambda: proc_environ(process.pid).get(GUARD) == "1", "default-renderer GL failure did not relaunch")
            app_env = proc_environ(process.pid)
            assert {key: app_env.get(key) for key in ACTIVATION_TOKENS} == ACTIVATION_TOKENS
            assert app_env.get("LIBGL_ALWAYS_SOFTWARE") == "1", app_env.get("LIBGL_ALWAYS_SOFTWARE")
            assert "libagterm-egl-compat.so" in Path(f"/proc/{process.pid}/maps").read_text(), \
                "the relaunch dropped the launcher's EGL shim"
            assert (Path(f"/proc/{process.pid}/fd/{fd}").resolve() != inherited), "an inherited fd survived exec"
            bounds = wait_for(lambda: fallback_notice_bounds(process.pid),
                              "software-rendering notice never received a positive GTK allocation")
            assert not visible(process.pid, OVERLAY), "the relaunched image still showed the GL-error overlay"
            new_windows = {w["id"] for w in window_list(local)} - original_ids
            assert len(new_windows) == 1, f"cold launch persisted {len(new_windows)} windows"
            window = new_windows.pop()
            session = wait_for(lambda: realized_session(local, window), "the launcher window's pane never realized")
            assert session["cwd"] == str(state / "launch-cwd"), session
            directories = list(runtime.glob("agterm-ghostty-*"))
            assert len(directories) == 1, f"expected only the live Ghostty runtime directory, got {directories}"
            concurrent.send_signal(signal.SIGCONT)
            assert concurrent.wait(timeout=15) == 0, "the concurrent directory launch failed to forward"
            launch_cwds = [str(state / name) for name in ("launch-cwd", "concurrent-cwd")]
            cwds = [session["cwd"] for session in window_sessions(local, window)]
            assert all(cwds.count(cwd) == 1 for cwd in launch_cwds), cwds
            verify_warm_launch(local, launcher, window, state, artifacts)
            wait_for(lambda: hook.exists() and hook.read_text().endswith("\n"), "app.launched hook lost its payload")
            events = [json.loads(line) for line in hook.read_text().splitlines()]
            assert [event["kind"] for event in events] == ["app.launched"], events
            output = state / "probe.json"
            probe = state / "probe.py"
            probe.write_text(PROBE)
            created = control_json(local, "session", "new", "--name", "glfb", "--window", window, "--json")
            assert created["ok"], created
            command = shlex.join(["/usr/bin/python3", str(probe), str(output)]) + "\n"
            for _ in range(12):
                control_json(local, "session", "type", command, "--target", created["result"]["id"],
                             "--window", window, "--json")
                if wait_for(output.exists, "", timeout=1, required=False):
                    break
            assert output.exists(), "relaunched pane never ran"
            child = json.loads(output.read_text())
            assert child == {"LIBGL_ALWAYS_SOFTWARE": None, GUARD: None}, child
            lines = log()
            assert_no_snapshot_allocation_warnings(lines)
            assert lines.count(RELAUNCH_LINE) == 1, lines
            version = "agterm: startup desktop OpenGL check failed: OpenGL 4.3 is required (4.2 available)"
            assert version in lines and lines.index(version) < lines.index(RELAUNCH_LINE), lines
            assert starts.read_text().splitlines() == ["start"], "app.launched hook ran more than once"
            print(f"OK: software-rendering notice has bounds {bounds.width}x{bounds.height} "
                  "and GTK logged no snapshot allocation warnings", flush=True)
            print("OK: GL 4.2 relaunched once, preserving activation tokens, three requests, "
                  "one runtime directory and one launch hook", flush=True)
        finally:
            if concurrent is not None and concurrent.poll() is None:
                concurrent.send_signal(signal.SIGCONT)
                stop(concurrent)
            if process.poll() is None:
                process.send_signal(signal.SIGCONT)
            stop(process)


def verify_overlay_without_relaunch(env, artifacts, label, failure, expect_relaunches, **extra):
    with tempfile.TemporaryDirectory(prefix="glfb-", dir="/tmp") as temporary:
        local = leg_env(env, Path(temporary), AGTERM_ATSPI_SURFACE_FAILURE=failure, **extra)
        process, log = start(local, BIN, label, artifacts)
        try:
            overlay = wait_for(lambda: named_prefix(find_app(process.pid), OVERLAY), f"{label}: GL-error overlay missing")
            assert "share/agterm/RENDERER" in overlay.get_name(), overlay.get_name()
            assert process.poll() is None, f"{label}: app exited"
            lines = log()
            assert lines.count(RELAUNCH_LINE) == expect_relaunches, (label, lines)
            assert (proc_environ(process.pid).get(GUARD) == "1") == bool(expect_relaunches), label
            print(f"OK: {label}: GL-error overlay after {expect_relaunches} relaunch(es)", flush=True)
        finally:
            stop(process)


def control_socket_flags(pid, path):
    rows = Path("/proc/net/unix").read_text().splitlines()
    inodes = {columns[6] for columns in map(str.split, rows) if len(columns) == 8 and columns[7] == path}
    sockets = {f"socket:[{inode}]" for inode in inodes}
    flags = []
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            if os.readlink(fd) not in sockets:
                continue
            info = (fd.parent.parent / "fdinfo" / fd.name).read_text()
            flags.append(int(next(line.split()[1] for line in info.splitlines() if line.startswith("flags:")), 8))
        except FileNotFoundError:
            continue  # Unrelated descriptors can close during the scan.
    return flags


def verify_late_failure(env, artifacts):
    with tempfile.TemporaryDirectory(prefix="glfb-", dir="/tmp") as temporary:
        local = leg_env(env, Path(temporary), AGTERM_ATSPI_SURFACE_FAILURE="gl-context:quick")
        process, log = start(local, BIN, "late", artifacts)
        try:
            wait_for(lambda: realized_session(local), "main pane must be working before the quick-terminal failure")
            assert "LIBGL_ALWAYS_SOFTWARE" not in proc_environ(process.pid), "late test inherited Mesa override"
            assert GUARD not in proc_environ(process.pid), "late test already used fallback"
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                connection.connect(local["AGTERM_CONTROL_SOCKET"])

                def server_flags():
                    flags = control_socket_flags(process.pid, local["AGTERM_CONTROL_SOCKET"])
                    return flags if len(flags) == 2 else None

                flags = wait_for(server_flags, "control listener and accepted connection must both be open", timeout=3)
                assert all(flag & os.O_CLOEXEC for flag in flags), f"control fd missing close-on-exec: {flags}"
            control_json(local, "quick", "show", "--json")
            wait_for(lambda: visible(process.pid, OVERLAY), "late GL-context failure did not use the OpenGL notice")
            assert not visible(process.pid, "Quick terminal failed to start."), "late failure used the generic notice"
            assert realized_session(local), "main pane stopped working after the quick-terminal failure"
            assert GUARD not in proc_environ(process.pid) and RELAUNCH_LINE not in log(), "late failure attempted an exec"
            print("OK: working main pane survived late GL failure with zero execs", flush=True)
        finally:
            stop(process)


def verify_gl_software_fallback(env):
    artifacts = Path(os.environ.get("AGTERM_UI_ARTIFACT_DIR", env["AGTERM_STATE_DIR"])) / "gl-fallback"
    artifacts.mkdir(parents=True, exist_ok=True)
    verify_egl_retry_without_software_relaunch(env, artifacts)
    verify_recovers_through_launcher(env, artifacts)
    verify_late_failure(env, artifacts)
    # A failure that software rendering does not cure stops after exactly one relaunch.
    verify_overlay_without_relaunch(env, artifacts, "no-loop", "gl-context:main", 1)
    verify_overlay_without_relaunch(env, artifacts, "disabled", "gl-context-hardware:main", 0,
                                    AGTERM_DISABLE_GL_FALLBACK="1")
