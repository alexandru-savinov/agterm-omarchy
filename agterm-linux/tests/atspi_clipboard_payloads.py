"""Real clipboard queries and protected paste must interpret the same bytes differently."""

import base64
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import time
import urllib.parse

from atspi_smoke import (NEGATIVE_SETTLE_SECONDS, activate, control_json, focus_window, launch, named,
                         press_x11_key, raw_control_json, stop, wait_for, window_list)
from gi.repository import Gdk, GLib, GObject, Gtk

READ_HEADING = "Allow a program to read the clipboard?"
PASTE_HEADING = "Paste this text?"
READER = r'''
import os,pathlib,select,sys,termios,time,tty
fd=sys.stdin.fileno(); previous=termios.tcgetattr(fd); reply=b""
try:
    tty.setraw(fd)
    os.write(1,b"\x1b]52;c;?\x07")
    deadline=time.monotonic()+20
    while time.monotonic()<deadline:
        if not select.select([fd],[],[],max(0,deadline-time.monotonic()))[0]: break
        chunk=os.read(fd,4096)
        if not chunk: break
        reply+=chunk
        pathlib.Path(sys.argv[1]).write_bytes(reply)
        if len(reply)>65536: raise RuntimeError("oversized clipboard reply")
        if reply.endswith(b"\x07") or reply.endswith(b"\x1b\\"): break
    pathlib.Path(sys.argv[1]).write_bytes(reply)
    pathlib.Path(sys.argv[2]).write_text("complete")
finally:
    termios.tcsetattr(fd,termios.TCSANOW,previous)
'''
COLLECTOR = r'''
import os,pathlib,select,sys,termios,tty
fd=sys.stdin.fileno(); previous=termios.tcgetattr(fd); data=b""
try:
    tty.setraw(fd)
    os.write(1,b"\x1b[?2004h" if sys.argv[3]=="true" else b"\x1b[?2004l")
    pathlib.Path(sys.argv[2]).write_bytes(data)
    pathlib.Path(sys.argv[1]).write_text("ready")
    while True:
        if not select.select([fd],[],[],1)[0]: continue
        chunk=os.read(fd,4096)
        if not chunk: break
        data+=chunk
        if len(data)>65536: raise RuntimeError("oversized paste input")
        pathlib.Path(sys.argv[2]).write_bytes(data)
finally:
    termios.tcsetattr(fd,termios.TCSANOW,previous)
'''


def verify_clipboard_payloads(env, state):
    artifacts = Path(os.environ.get("AGTERM_UI_ARTIFACT_DIR", state)) / "clipboard-payloads"
    artifacts.mkdir(parents=True, exist_ok=True)
    Gtk.init()
    clipboard = Gdk.Display.get_default().get_clipboard()
    mixed = "agterm λ\r\nCRLF\rCR\nLF"
    uri = "file:///tmp/one%20two\r\nfile:///tmp/three\r\n"
    for label, bracketed, protection, trust_bracketed in (
            ("protected", False, True, True), ("bracketed", True, True, True),
            ("bracketed-asks", True, True, False), ("unprotected", False, False, True)):
        root = Path(state) / label
        root.mkdir()
        (root / "settings.json").write_text(json.dumps({"restoreMode": "none"}))
        (root / "config").mkdir()
        (root / "config/ghostty.conf").write_text(
            "clipboard-read = ask\nclipboard-paste-protection = " + str(protection).lower()
            + "\nclipboard-paste-bracketed-safe = " + str(trust_bracketed).lower() + "\n")
        reader, collector = root / "reader.py", root / "collector.py"
        reader.write_text(READER)
        collector.write_text(COLLECTOR)
        local = dict(env, AGTERM_STATE_DIR=str(root), AGTERM_CONTROL_SOCKET=str(root / "agterm.sock"))
        process, app = launch(local)
        drag_sources = []

        def pump():
            context = GLib.MainContext.default()
            while context.pending():
                context.iteration(False)

        def until(predicate, message, timeout=10):
            def served():
                pump()
                return predicate()
            return wait_for(served, message, timeout=timeout)

        def set_text(text):
            value = GObject.Value(GObject.TYPE_STRING)
            value.set_string(text)
            clipboard.set(value)
            assert clipboard.is_local(), "fixture clipboard ownership failed"

        def set_copied_files(text):
            """A file-manager copy: text/uri-list beside a text form, as Nautilus offers it. The text form is
            what GDK serializes for a file list: native paths, one per line."""
            paths = [urllib.parse.unquote(urllib.parse.urlsplit(line).path) for line in text.splitlines() if line]
            value = GObject.Value(GObject.TYPE_STRING)
            value.set_string("\n".join(paths))
            clipboard.set_content(Gdk.ContentProvider.new_union([
                Gdk.ContentProvider.new_for_bytes("text/uri-list", GLib.Bytes.new(text.encode())),
                Gdk.ContentProvider.new_for_value(value)]))
            assert clipboard.is_local(), "fixture clipboard ownership failed"
            assert clipboard.get_formats().contain_mime_type("text/uri-list"), "fixture uri-list not advertised"

        def answer(heading, response):
            until(lambda: named(app, heading), f"{heading} did not appear")
            activate(until(lambda: named(app, response, role="button"), f"{response} button missing"))
            until(lambda: named(app, heading) is None, f"{heading} did not close")

        def start(command, name):
            result = control_json(local, "session", "new", "--name", name, "--window", window, "--json")
            assert result["ok"], result
            session = result["result"]["id"]
            result = control_json(local, "session", "type", shlex.join(command) + "\n",
                                  "--target", session, "--window", window, "--json")
            assert result["ok"], result
            return session

        def paste(text, drop=False, session=None):
            if session is not None:
                result = raw_control_json(local, {
                    "cmd": "session.paste.text",
                    "target": session,
                    "args": {"window": window, "text": text},
                })
                assert result["ok"], result
                return
            if not drop:
                press_x11_key("ctrl+shift+v", process.pid)
                return
            focus_window(process.pid)
            target_id = subprocess.check_output(["xdotool", "getactivewindow"], text=True, timeout=10).strip()
            target_pid = int(subprocess.check_output(["xdotool", "getwindowpid", target_id], text=True, timeout=10))
            assert target_pid == process.pid, "drag target is not the fixture application"
            title = f"agterm clipboard drag fixture {len(drag_sources)}"
            source = Gtk.Window(title=title)
            drag_sources.append(source)
            source.set_default_size(200, 100)
            label = Gtk.Label(label="Drag fixture text")
            source.set_child(label)
            drag = Gtk.DragSource.new()
            drag.set_actions(Gdk.DragAction.COPY)
            value = GObject.Value(GObject.TYPE_STRING)
            value.set_string(text)
            provider = Gdk.ContentProvider.new_for_value(value)
            events = []
            def prepare(*_args):
                events.append("prepare")
                print("measured: GTK drag prepared formats=" + provider.ref_formats().to_string(), flush=True)
                return provider
            drag.connect("prepare", prepare)
            drag.connect("drag-begin", lambda *_args: events.append("begin"))
            drag.connect("drag-end", lambda _source, operation, deleted:
                         events.append(f"end: action={operation.get_selected_action()} delete={deleted}"))
            def cancelled(_source, _operation, reason):
                events.append(f"cancel: {reason}")
                return False
            drag.connect("drag-cancel", cancelled)
            drag.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            source.add_controller(drag)
            source.present()
            driver = None
            try:
                def source_window():
                    found = subprocess.run(["xdotool", "search", "--onlyvisible", "--name",
                                            "^" + title + "$"], text=True, capture_output=True)
                    return found.stdout.splitlines()[0] if found.returncode == 0 else None
                source_id = until(source_window, "drag source did not map")
                subprocess.run(["xdotool", "windowmove", "--sync", source_id, "20", "20"], check=True, timeout=10)
                subprocess.run(["xdotool", "windowactivate", "--sync", source_id], check=True, timeout=10)
                def center(window_id):
                    geometry = dict(line.split("=", 1) for line in subprocess.check_output(
                        ["xdotool", "getwindowgeometry", "--shell", window_id], text=True, timeout=10).splitlines())
                    return int(geometry["X"]) + int(geometry["WIDTH"]) // 2, int(geometry["Y"]) + int(geometry["HEIGHT"]) // 2
                sx, sy = center(source_id)
                tx, ty = center(target_id)
                print(f"measured: drag {source_id} at {(sx, sy)} to app {target_id} at {(tx, ty)}", flush=True)
                driver = subprocess.Popen(["xdotool", "mousemove", "--sync", str(sx), str(sy), "mousedown", "1",
                                           "sleep", "0.2", "mousemove", "--sync", str(sx + 25), str(sy),
                                           "sleep", "0.2", "mousemove", "--sync", str(tx), str(ty),
                                           "sleep", "1", "mousemove", "--sync", str(tx + 10), str(ty + 10),
                                           "sleep", "1", "mouseup", "1"])
                until(lambda: driver.poll() is not None, "drag driver did not finish")
                assert driver.returncode == 0, "drag input failed"
                until(lambda: "begin" in events, "real GTK drag never began")
                subprocess.run(["import", "-window", "root", str(artifacts / f"drag-{len(drag_sources)}.png")],
                               check=True, timeout=10)
                print(f"measured: GTK drag events {events}", flush=True)
            finally:
                if driver is not None and driver.poll() is None:
                    driver.terminate()
                    driver.wait(timeout=5)
                pump()

        def remains_empty(output, reason):
            deadline = time.monotonic() + NEGATIVE_SETTLE_SECONDS
            while time.monotonic() < deadline:
                pump()
                assert process.poll() is None, "frontend exited during clipboard validation"
                assert output.read_bytes() == b"", reason
                time.sleep(0.05)

        try:
            window = until(lambda: next((row["id"] for row in window_list(local) if row.get("active")), None),
                           "clipboard test window did not become active")
            if label == "protected":
                # A query reads the clipboard's text form byte for byte, a file-manager copy included:
                # only a paste turns a file list into paths.
                copied_text = "/tmp/one two\n/tmp/three"
                for kind, payload, offer in (("mixed", mixed, set_text), ("uri", uri, set_text),
                                             ("files", copied_text, lambda _: set_copied_files(uri))):
                    for response in ("Allow", "Deny"):
                        offer(payload)
                        output = artifacts / f"{label}-read-{kind}-{response}.reply"
                        complete = artifacts / f"{label}-read-{kind}-{response}.complete"
                        start(["/usr/bin/python3", str(reader), str(output), str(complete)], f"read-{kind}-{response}")
                        until(lambda: named(app, READ_HEADING), "OSC52 read did not ask permission")
                        assert not output.exists(), "clipboard query completed before consent"
                        answer(READ_HEADING, response)
                        until(complete.exists, "clipboard query did not finish", timeout=25)
                        match = re.fullmatch(rb"\x1b\]52;c;([A-Za-z0-9+/=]*)(?:\x07|\x1b\\)", output.read_bytes())
                        assert match, f"invalid OSC52 response: {output.read_bytes()!r}"
                        expected = payload.encode() if response == "Allow" else b""
                        actual = base64.b64decode(match[1], validate=True)
                        assert actual == expected, (
                            f"{kind} OSC52 {response} did not preserve the exact expected bytes: {actual!r} != {expected!r}")
                        print(f"OK: exact {kind} OSC52 {response}", flush=True)
            payloads = (("cr", "one\rtwo"), ("lf", "one\ntwo"))
            if label == "protected":
                payloads += (("uri", uri), ("drop-cr", "one\rtwo"), ("drop-lf", "one\ntwo"), ("drop-uri", uri))
            if label in ("protected", "bracketed"):
                payloads += (("control-lf", "controlled\npaste"),)
            for kind, payload in payloads:
                ready, output = root / f"{kind}.ready", artifacts / f"{label}-{kind}.input"
                session = start(["/usr/bin/python3", str(collector), str(ready), str(output), str(bracketed).lower()],
                                f"paste-{label}-{kind}")
                until(ready.exists, "raw paste receiver did not start")
                if kind == "uri":
                    # The paths come from the owner's uri-list; plain file:// text round-trips as literal text.
                    set_copied_files(payload)
                else:
                    set_text("clipboard-fallback-sentinel-313" if kind.startswith(("drop-", "control-")) else payload)
                paste(payload, drop=kind.startswith("drop-"), session=session if kind == "control-lf" else None)
                must_ask = protection and not (bracketed and trust_bracketed) and not kind.endswith("uri")
                if must_ask:
                    def unsafe_prompt():
                        assert output.read_bytes() == b"", f"{label}/{kind}: unsafe paste reached the PTY before consent"
                        return named(app, PASTE_HEADING)
                    until(unsafe_prompt, f"{label}/{kind}: unsafe paste was not confirmed")
                    answer(PASTE_HEADING, "Cancel")
                    remains_empty(output, "cancelled paste delivered bytes")
                    paste(payload, drop=kind.startswith("drop-"), session=session if kind == "control-lf" else None)
                    answer(PASTE_HEADING, "Paste")
                # A drop and a clipboard paste both shell-escape file paths, so each stays one word
                # (LinuxPastePolicy and LinuxClipboardPolicy.pastedPaths).
                if kind in ("drop-uri", "uri"):
                    normalized = "/tmp/one\\ two /tmp/three"
                else:
                    # Ghostty 1.4 frames a bracketed paste byte for byte and turns LF into CR otherwise
                    # (input/paste.zig encode); a lone CR is held by its isSafe, so nothing rewrites it here.
                    normalized = payload
                expected = (("\x1b[200~" + normalized + "\x1b[201~") if bracketed
                            else normalized.replace("\n", "\r")).encode()
                try:
                    until(lambda: output.read_bytes() == expected, f"{label}/{kind}: paste bytes differ from expected")
                except AssertionError:
                    try:
                        prompt = named(app, PASTE_HEADING) is not None
                    except Exception as error:  # the diagnostic must not mask the failure it explains
                        prompt = f"unknown ({error!r})"
                    raise AssertionError(
                        f"{label}/{kind}: paste bytes differ from expected: actual {output.read_bytes()!r}, "
                        f"expected {expected!r}, paste prompt open {prompt}, "
                        f"offered {clipboard.get_formats().to_string()}") from None
                assert named(app, PASTE_HEADING) is None, "paste left an unexpected confirmation dialog"
                print(f"OK: {label}/{kind} actual paste bytes; confirmation={must_ask}", flush=True)
        finally:
            stop(process)
            for source in drag_sources:
                source.close()
            pump()
    print("OK: exact OSC52 text and URI-looking bytes; protected paste cancellation/allow, bracketed and configured policy")
