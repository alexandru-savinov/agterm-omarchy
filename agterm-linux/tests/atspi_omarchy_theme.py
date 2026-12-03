"""Read the same terminal's painted background across Omarchy theme publications."""

import os
from pathlib import Path
import signal
import subprocess
import time

from atspi_prefs_combo import (close_preferences, label_counts, open_preferences,
                              preferences_row, read_settings)
from atspi_smoke import (NEGATIVE_SETTLE_SECONDS, activate, control_json, launch, mouse_click,
                         preferences_window, press_x11_key, stop, type_x11_text, wait_for)
from x11_capture import capture


def verify_omarchy_theme(env):
    state = Path(env["AGTERM_STATE_DIR"])
    current = Path(env["HOME"]) / ".local/state/omarchy/current"
    directory = current / "theme"
    directory.mkdir(parents=True)
    generation = current / "theme.generation"
    theme_a, theme_b, theme_c, scoped_color = "315286", "793759", "396B4F", "524475"

    def colors(background):
        return f"background = #{background}\nforeground = #FFFFFF\n"

    (directory / "ghostty.conf").write_text(colors(theme_a), encoding="utf-8")
    generation.write_text("1\n", encoding="utf-8")
    # Omarchy ignores XDG_STATE_HOME, so a conflicting directory there must be ignored.
    alternate = state / "xdg/omarchy/current/theme"
    alternate.mkdir(parents=True)
    (alternate / "ghostty.conf").write_text(colors("FF0000"), encoding="utf-8")
    scoped = state / "config/ghostty.conf"
    scoped.parent.mkdir()
    local = dict(env, XDG_STATE_HOME=str(state / "xdg"))

    process, app = launch(local)
    try:
        window = subprocess.check_output(
            ["xdotool", "search", "--sync", "--onlyvisible", "--pid", str(process.pid)],
            text=True, timeout=8).splitlines()[-1]
        raw_geometry = subprocess.check_output(
            ["xdotool", "getwindowgeometry", "--shell", window], text=True, timeout=5)
        geometry = dict(line.split("=", 1) for line in raw_geometry.splitlines())
        # Sample the lower right of the terminal, well inside its text area and away from the prompt.
        x = int(geometry["X"]) + int(geometry["WIDTH"]) * 3 // 4
        y = int(geometry["Y"]) + int(geometry["HEIGHT"]) * 3 // 4

        def terminal_pixel():
            return capture().new_subpixbuf(x, y, 1, 1).get_pixels()[:3]

        def expect(background, stage):
            expected = bytes.fromhex(background)
            last = None

            def painted():
                nonlocal last
                assert process.poll() is None, f"agterm exited during {stage}"
                last = terminal_pixel()
                return last == expected

            if not wait_for(painted, "", required=False):
                raise AssertionError(f"{stage}: terminal pixel was #{last.hex()}, expected #{background}")
            print(f"OK: Omarchy terminal pixel #{background} after {stage}", flush=True)

        expect(theme_a, "launch")

        staged = current / "next-theme"
        staged.mkdir()
        (staged / "ghostty.conf").write_text(colors(theme_b), encoding="utf-8")
        # Reproduce Omarchy's deletion before the rename. Keep the gap open longer than the
        # debounce and force a signal reload while the old color file is absent.
        (directory / "ghostty.conf").unlink()
        directory.rmdir()
        os.kill(process.pid, signal.SIGUSR2)
        deadline = time.monotonic() + 0.65
        while time.monotonic() < deadline:
            actual = terminal_pixel()
            assert actual == bytes.fromhex(theme_a), f"theme flashed to #{actual.hex()} during the directory swap"
            time.sleep(0.05)
        print("OK: previous Omarchy terminal pixel held through the deletion gap and SIGUSR2", flush=True)
        staged.rename(directory)
        generation.write_text("2\n", encoding="utf-8")
        expect(theme_b, "directory replacement and generation bump")

        replacement = directory / "ghostty.conf.new"
        replacement.write_text(colors(theme_c), encoding="utf-8")
        replacement.replace(directory / "ghostty.conf")
        expect(theme_c, "atomic edit in the replacement directory")

        scoped.write_text(colors(scoped_color), encoding="utf-8")
        os.kill(process.pid, signal.SIGUSR2)
        expect(scoped_color, "SIGUSR2 reload of the scoped override")

        scoped.unlink()
        result = control_json(local, "theme", "set", "Dracula", "--json")
        assert result["ok"], result
        expect("282A36", "explicit agterm theme selection")
        (directory / "ghostty.conf").write_text(colors(theme_a), encoding="utf-8")
        generation.write_text("3\n", encoding="utf-8")
        os.kill(process.pid, signal.SIGUSR2)
        expect("282A36", "Omarchy generation bump with an explicit agterm theme")
        scoped.write_text(colors(scoped_color), encoding="utf-8")
        os.kill(process.pid, signal.SIGUSR2)
        expect(scoped_color, "scoped override of an explicit agterm theme")

        scoped.unlink()
        automatic = "Automatic (Omarchy)"
        open_preferences(app, process.pid, "Appearance")
        row = wait_for(lambda: preferences_row(app, "Theme"), "Theme preference is missing")
        before = label_counts(app)
        actions = row.get_action_iface()
        if actions and actions.get_n_actions() > 0:
            activate(row)
        else:
            mouse_click(lambda: preferences_row(app, "Theme"), process.pid, button="left")
        wait_for(lambda: label_counts(app) != before, "Theme choice list did not open")
        # The list may initially be scrolled to Dracula. Search like the appearance-follow test
        # so Automatic can be selected even when its unfiltered row is off-screen.
        type_x11_text(automatic, process.pid)
        wait_for(lambda: label_counts(app).get(automatic, 0) > before.get(automatic, 0),
                 "Theme search did not expose Automatic (Omarchy)")
        press_x11_key("Down", process.pid)
        press_x11_key("Return", process.pid)
        wait_for(lambda: read_settings(local).get("theme") == "agterm", "Automatic theme was not saved")
        close_preferences(app, process.pid)
        expect(theme_a, "resuming Automatic (Omarchy) in Appearance")

        paired = control_json(local, "theme", "set", "Dracula", "--dark", "Dracula", "--json")
        assert paired["ok"] and paired["result"]["sync"], paired
        expect("282A36", "explicit appearance pair selected by agtermctl")
        resumed = control_json(local, "theme", "set", automatic, "--json")
        assert resumed["ok"] and resumed["result"]["theme"] == automatic, resumed
        assert not resumed["result"]["sync"] and "dark" not in resumed["result"], resumed
        listed = control_json(local, "theme", "list", "--json")
        assert listed["result"]["theme"] == automatic and automatic in listed["result"]["themes"], listed
        assert not wait_for(lambda: preferences_window(app), "", timeout=NEGATIVE_SETTLE_SECONDS, required=False), (
            "theme.set opened Preferences while resuming Automatic (Omarchy)")
        expect(theme_a, "resuming Automatic (Omarchy) over the control socket")
    finally:
        stop(process)
