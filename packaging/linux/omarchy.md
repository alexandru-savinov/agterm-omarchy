# Omarchy / Arch Linux

The build scripts select `x86_64` or `aarch64` from the machine running the GTK4 frontend build.
An x86_64 archive cannot run in an ARM64 VM.
Automatic releases are published only after both architectures' archives pass the containerized Omarchy/Hyprland
native gates; for example, [run 44882977083](https://github.com/alexandru-savinov/agterm-omarchy/actions/runs/44882977083)
gated x86_64 and aarch64 before publishing `omarchy-v0.43.0.2`.
See [Releases and verification](../../README.md#releases-and-verification) for what the gates cover.
Earlier hand-run ARM64 acceptance at [`6775c336`](https://github.com/alexandru-savinov/agterm-omarchy/tree/48e70b33651ca8855f8cef5bd57f50afa67ed291/docs/evidence/omarchy-6775c336-2026-11-01)
and [`fd85fc58`](https://github.com/alexandru-savinov/agterm-omarchy/tree/4d05d60c928c52b04df2ba51c1861cc1b90b8326/docs/evidence/omarchy-fd85fc58-2026-11-01) is kept as history.
A fresh source build needs its own validation.

## Install from source

Clone this collaboration repository's integrated `main` branch:

```bash
git clone --branch main https://github.com/alexandru-savinov/agterm-omarchy.git
cd agterm-omarchy
scripts/setup-omarchy.sh
mise exec swift@6.3.2 -- scripts/install-linux.sh
```

`omarchy` is the coordinated candidate branch; use the task's exact branch/SHA when reproducing a
candidate, and keep that identity with the resulting archive and test records.
The inherited upstream `master` / `linux-port` names are not this fork's normal clone route.
Prebuilt archives are on [this fork's releases](https://github.com/alexandru-savinov/agterm-omarchy/releases);
the [README](../../README.md#install) shows how to verify and install one.
The archives use host GTK4, libadwaita, WebKitGTK 6.0 (`webkitgtk-6.0` on Omarchy and Arch), and libcurl.
The installer also needs Python 3.
The source Linux fork's DEB/RPM releases are separate builds, not Omarchy artifacts from this checkout.

Run setup as the desktop user.
It uses `sudo pacman -Syu --needed` for system dependencies, preserving Arch's full-upgrade requirement;
review pacman's transaction before accepting it.
`--skip-packages` skips that transaction when dependencies are already provisioned.
Use `scripts/setup-omarchy.sh --with-ui-tests` during setup if you plan to run the test commands below.
It adds Xvfb, xauth, Openbox, xdotool, Python GObject/AT-SPI and `grim`.
Python, jq (Codex status hooks) and ImageMagick (`magick`) are in the base dependency list; the Hyprland test desktop must supply `hyprctl`.

Setup installs Swift 6.3.2 from the official Ubuntu 24.04 toolchain through mise and ensures Zig 0.17.0
is available, then builds pinned libghostty and zmx with `scripts/setup-linux.sh`.
If Zig reports a dependency TLS handshake failure or an HTTP connection reset, the build helper retries
that archive with curl's certificate verification; Zig still hashes it and the original manifest still
selects the package.
Runtime source, compiler caches, and fallback downloads use `/var/tmp` by default because Omarchy's
`/tmp` is usually backed by RAM; an explicit `TMPDIR` overrides that choice.
Ghostty and zmx share a content-addressed dependency cache during setup.
The zmx helper uses an explicit `x86_64-linux-gnu.2.39` or `aarch64-linux-gnu.2.39` target
and Zig's `baseline` CPU, so release binaries do not require the build runner's CPU extensions.
Its cache records that target and CPU in `BUILD_POLICY` alongside the pinned source/patch `REVISION`.
Setup rejects older caches without that policy, mismatched policies, and wrong-architecture helpers
before executing them, then rebuilds zmx while retaining any independently verified Ghostty cache.
The Swift platform is explicit because older mise releases construct a nonexistent `archarm` download URL.
Arch's `libxml2-legacy` supplies Swift's required `libxml2.so.2` ABI.
Only ncurses aliases live in `~/.local/share/agterm/swift-compat` (or under `XDG_DATA_HOME`);
the build helpers add that directory to their environment without changing shell startup files.
Build helpers honor an explicit `SWIFT` executable first, then `swift` on `PATH` only at 6.3.2, then mise.
The install example selects Swift 6.3.2 through mise; if `SWIFT` is already set, ensure it also names that version.

The personal installer places the complete runtime under `~/.local/lib/agterm`, commands under
`~/.local/bin`, and an **agterm** launcher in the desktop application menu.
The installer builds Release; `--no-build` uses the checkout's existing `.build/release` products,
and `--payload DIR` installs an extracted archive directory (such as `agterm-stage/`) without building.
Before replacing a payload or writing a launcher, the installer rejects an incomplete payload
or one with shared library or loader errors.
It reports the loader errors and names Omarchy/Arch packages for missing libraries when known.
`ldd` may execute code from the payload.
Use `--payload` only with trusted archives and follow the [README verification steps](../../README.md#install)
for `SHA256SUMS` and the build attestation first.
If `ldd` is unavailable, the installer warns and continues.
Failed or interrupted upgrades restore the previous payload and managed launcher/icon files; if restoration fails, the installer reports the retained recovery directory.
Use `--prefix /another/prefix` (or `PREFIX=/another/prefix`) on the install command for another destination;
the installer warns when that prefix's `share/` is not on the XDG data path, where launchers look.
`--uninstall` removes exactly the files the installer recorded and keeps state in `~/.local/share/agterm`
and configuration in `~/.config/agterm`; add `--purge-state` to delete the state directory too,
including setup's `swift-compat`.
Because `--purge-state` deletes `swift-compat`, and the build helpers silently skip a missing one,
run `scripts/setup-omarchy.sh --skip-packages` again before rebuilding from source after a purge.

### Agent status hooks

On Omarchy, activate agterm's status hooks for Claude Code, Codex, Pi, and OpenCode with one command:

```sh
agtermctl integration status
agtermctl integration install hooks --dry-run
agtermctl integration install hooks
```

Run these commands as your desktop user from the agterm installation you want the hooks to use.
Use `/usr/bin/agtermctl` to select the Arch package when a personal install also appears on your PATH.
The package leaves activation to you.
The installer creates missing profiles for detected Claude Code, Codex, Pi, and OpenCode executables and reports skipped agents.
The bulk install also adds GitHub Copilot CLI and Antigravity CLI hooks when their profile directories already exist.
Copilot CLI uses `COPILOT_HOME` or `~/.copilot`, and Antigravity CLI uses `~/.gemini/config`.
It keeps existing settings and other integrations such as herdr, saves the first version of each changed configuration file as `.bak`, and can be rerun safely.
Same-named user-owned plugins, incompatible Codex TOML, and custom or edited Copilot and Antigravity hooks are reported as conflicts.
Rerun the bulk install after moving agtermctl to refresh the shared scripts even when the hook JSON is current.
Updates publish complete files and shared assets atomically.
First backups are independent copies synced before a change.
An unusable backup path blocks the affected update or removal.
The CLI checks for edits before replacing a file.
An editor save made between that check and the replacement rename can be lost.

Use `--only claude`, `--only codex`, `--only pi`, or `--only opencode` to activate an individual agent.
Claude Code honors `CLAUDE_CONFIG_DIR`, Codex honors `CODEX_HOME`, Pi honors `PI_CODING_AGENT_DIR`, and OpenCode honors `OPENCODE_CONFIG_DIR` and `XDG_CONFIG_HOME`.
Pi accepts a local `file://` URL, and the OpenCode CLI integration treats an empty `OPENCODE_CONFIG_DIR` as unset.
The CLI detects OpenCode on `PATH` or in `~/.local/bin` and uses its reported major.
The CLI and the GTK Integrations settings use `mise which opencode` for Omarchy's mise shims to avoid triggering a lazy install.
If mise does not resolve a usable binary, detection checks later `PATH` entries for a standalone OpenCode executable.
If the probe fails and no fallback is available, the CLI reports the cause and skips OpenCode while continuing with the other agents.
Use `--opencode-version v1` or `--opencode-version v2` as a fallback when detection is unavailable.
The CLI requires that choice if detection is unavailable and the global and override directories contain different managed versions.
OpenCode v1 reuses an existing managed global plugin when the override has no managed v1 copy.
During a dry run, the CLI reads an existing entrypoint or uses the supplied fallback to preview OpenCode without running the agent or shell startup.

To opt out of OpenCode while activating the other hooks, run `agtermctl integration install hooks --opencode-version skip`.
Add `--only opencode` to save the choice without activating any other hooks.
agterm saves the preference in `~/.config/agterm/opencode-hooks` and skips OpenCode detection and setup on later hook installs.
Run `agtermctl integration opencode enable` to back up and clear the preference, then run the hook install command when ready.
If a backup already exists, the command preserves it and saves the current preference under a fresh backup name.
The preference controls future installs. To remove an existing plugin, use the uninstall command below.

`integration status` uses the hook installer's version probe and profile selection when checking existing OpenCode plugins.
It reports `Not installed` when the detected major's entrypoint is absent, even if a previous version left its plugin on disk.
In `integration status --json`, the OpenCode item's Boolean `agentInstalled` reports executable availability independently of the plugin state.
While opted out, status lists existing managed entrypoints and reports that their compatibility with the current OpenCode major is unverified.
It reports duplicate managed v1 copies as a conflict and flags missing, unrecognized, or stale copies of the required `agterm-agent-status.sh` wrapper.
After moving or reinstalling agterm, rerun hook installation to update a wrapper that still points to the removed `agtermctl`.
If Codex hooks are disabled through `features.hooks` or its `features.codex_hooks` alias, or `hooks.json` already registers an agterm command, the CLI reports the setting or conflict for you to resolve.
Review Codex's new commands with `/hooks` to trust them, then restart OpenCode and restart Pi or run `/reload` there.

To remove an agent's entries, use the same profile environment:

```sh
agtermctl integration uninstall hooks --only claude
agtermctl integration uninstall hooks --only codex
agtermctl integration uninstall hooks --only pi
agtermctl integration uninstall hooks --only opencode
```

Removal preserves other hooks, backups, and the shared agterm scripts that other installed agents may use.
A shared asset refresh replaces a script only when its bytes match a shipped version, including pristine wrappers generated with a previous `agtermctl` path.
After moving `agtermctl`, rerun hook installation to archive those wrappers and regenerate them for the current path.
The refresh reports the path of a customized script and leaves it in place.
It saves recognized older bytes under `.agterm-previous` and keeps retired shipped scripts, Pi and OpenCode plugins, and their backups at their existing paths.
Only the agent installer creates or updates those plugins, including when an agent's plugin directory points into the shared tree.
The refresh checks both default and selected agent profiles and reports any configuration file, shell startup file, or CLI that resolves inside the shared tree.
It also reports a conflict if a profile symlink loops or exceeds the resolution limit.
If a plugin changes just before removal, agterm restores the moved file or reports the sibling path where it was saved.
OpenCode removal also checks the global v1 plugin directory because OpenCode v1 loads it alongside an override.
Customized Pi and OpenCode plugins are kept and reported as conflicts.
If agterm has already been removed, reinstall it to run the uninstall command or remove the entries by hand.
Claude's guarded commands exit quietly after package removal.
With an executable `/usr/bin/timeout`, Claude's packaged launcher gives each control request three seconds, with one extra second before forced termination.

### Other integration files

Remove the following files or entries by hand after using the broader **Preferences ▸ Integrations** plans
if you want to clean up after uninstalling:
- the agent-status scripts in `~/.config/agterm/agent-status/`, which carry the `agtermctl` path baked
  in at install time (kept with the rest of `~/.config/agterm`);
- the hook entries merged into `~/.claude/settings.json` and the agterm hook block in
  `~/.codex/config.toml`, which run those scripts;
- the `# >>> agterm agent-status >>>` block in `~/.zshrc`, `~/.bashrc` and `~/.config/fish/config.fish`;
- the skill copy in `~/.claude/skills/agterm` and `~/.codex/skills/agterm`, plus the Pi extension
  (`~/.pi/agent/extensions/agterm-status.ts`) and the OpenCode plugin when those were installed.

The copied scripts only send status from an agterm session.
The skill keeps documenting `agtermctl` even after the executable is removed.
For a VM with the documented EGL failure, add `--software-rendering` when installing; see [Rendering](#rendering).
The installed runtime includes Swift libraries, libghostty, zmx, themes, shell integration, terminfo,
and the agent integration resources; the source checkout is not needed to run it.

Launch **agterm** from Omarchy's application launcher, or run:

```bash
~/.local/bin/agterm-linux
```

GTK selects native Wayland in a Hyprland session.
agterm follows Omarchy’s terminal colors automatically when `~/.local/state/omarchy/current/theme/` exists.
It loads the colors from `ghostty.conf` on startup and updates open terminals when you run `omarchy theme set`.
Running terminals keep the last valid Omarchy palette while the staged color file is unavailable.
Omarchy uses the same path under `$HOME` even when `XDG_STATE_HOME` is set.
An explicit agterm theme takes precedence over Omarchy, and your agterm-scoped `ghostty.conf`
can override individual colors from either source when the Omarchy color layer is available.
Select **Automatic (Omarchy)** under **Settings ▸ Appearance ▸ Terminal ▸ Theme** to resume following
after choosing an agterm theme.
The same choice is available through `agtermctl theme set "Automatic (Omarchy)"` and appears in `agtermctl theme list`.
**Follow Omarchy** under **Settings ▸ General ▸ Ghostty Config** also follows Omarchy’s terminal fonts, padding, and cursor blink.
`omarchy font set` and `omarchy display text size` update open terminals through `~/.config/ghostty/config`.
agterm reads only `font-family`, `font-size`, `window-padding-x`, `window-padding-y`, and `cursor-style-blink` from that file.
It keeps the font fallback order and retains the last valid settings during a malformed or oversized rewrite.
An out-of-range font size or padding assignment is skipped while the other valid settings still apply.
Ghostty applies padding changes to new terminals.
If the file is absent, terminals use agterm’s defaults, including 8 pt horizontal and 6 pt vertical padding and a blinking cursor.
Explicit agterm and scoped Ghostty settings take precedence, and each pane keeps its zoom.
An installed font family named in the terminal configuration takes precedence over Omarchy’s system monospace fallback.
Configuration reload also checks for changes to Fontconfig, including the system monospace alias.
Use **Reset** under **Settings ▸ Appearance ▸ Terminal** to return the terminal settings to automatic defaults.
Turning off **Follow Omarchy** disables the automatic integration.

With **Follow Omarchy** enabled, Shift+Enter sends CSI-u (`ESC[13;2u`), Alt+Shift+Enter sends `ESC[13;4u`, and Shift+Insert pastes from the clipboard.
These shortcuts also apply with an explicit agterm color theme.
Bindings in your agterm-scoped or inherited Ghostty configuration take precedence over these defaults.

With **Use my global Ghostty config** enabled, the usual full Ghostty import supplies these settings.
On Linux, `SIGUSR2` reloads the Ghostty configuration, including on systems without Omarchy.

On upgrade, existing Omarchy profiles on the seeded agterm theme or Ghostty’s default start following Omarchy.
If you picked the agterm theme on purpose, select it again in **Settings ▸ Appearance ▸ Terminal ▸ Theme**.
If you set the terminal to 13 pt on purpose, set it again in **Settings ▸ Appearance ▸ Terminal ▸ Default font size**.

No Hyprland configuration or default terminal selection is changed by installation.

### Omarchy terminal launches

When you select agterm as the default terminal in Omarchy, Super+Return opens a new tiled window in the existing agterm process if it is running.
The window uses the directory Omarchy passes to `xdg-terminal-exec`.
Relative directories resolve against the launcher's working directory.
If the requested directory is missing, agterm uses the launcher's working directory when available, then its normal default.
Reading the actual cwd of a focused agterm pane after `cd` still requires an Omarchy-side integration.
Omarchy's current cwd helper can query kitty or guess from child processes, which cannot reliably identify a focused agterm pane across windows and splits.

Omarchy's TUI and presentation launchers use `--app-id` plus `-e` to open a separate ephemeral terminal.
It reads agterm's terminal settings and config, runs the requested command with its arguments, and closes when the command exits or the window closes.
Each invocation starts a GTK process. Its Wayland app ID lets Hyprland apply window rules and lets Omarchy find an existing TUI window.
Ephemeral terminals have no saved workspaces, control socket, launch hooks, or zmx session.

For an optional dedicated shortcut on Lua-based Hyprland (0.55 and later), add this to the user
bindings file loaded by your configuration and reload Hyprland:

```lua
hl.bind("SUPER + SHIFT + Return", hl.dsp.exec_cmd(os.getenv("HOME") .. "/.local/bin/agterm-linux"))
```

Older Hyprland configurations use the following in `~/.config/hypr/bindings.conf`:

```ini
bind = SUPER SHIFT, Return, exec, ~/.local/bin/agterm-linux
```

Choose a chord that is unused in your configuration.
See the [Wayland support matrix](../../agterm-linux/docs/x11-wayland.md) for compositor-owned behavior
such as window placement and blur.

### Enable agterm as the Omarchy default terminal

With Omarchy’s Lua-based Hyprland configuration, run this as your desktop user to make agterm the default terminal.
It also gives agterm terminal copy and paste on Super+C and Super+V and Omarchy’s terminal opacity of 0.985 when active and 0.96 when inactive.

```bash
agtermctl integration omarchy enable
agtermctl integration omarchy status
```

The command installs a user-owned `hypr/agterm-omarchy.lua` module and adds a marked include to your existing `hypr/hyprland.lua`.
The module defaults to Ghostty’s `0.2` touchpad scroll factor for agterm and its Omarchy TUI windows, with personal rules loaded afterward taking precedence.
Enable also puts `io.github.melonamin.agterm.desktop` first in `$XDG_CONFIG_HOME/xdg-terminals.list` (default `~/.config/xdg-terminals.list`) and saves the original in a private restore record next to it.
An existing first entry for agterm stays under your control.
Use `agtermctl integration omarchy disable` to remove the marked Lua integration and restore the terminal list byte for byte, or remove the list if enable created it.
Edits outside the Lua block are preserved. If you changed the list while enabled, disable keeps your edits and reports where it archived the restore record. You can then enable again using your edited list as the starting point.
Symlinked and conflicting managed files are protected from replacement.

Upgrades preserve your existing selection until you explicitly run enable.
Status reports when an older desktop entry or a different `agtermctl` on PATH shadows the package, and enable prints a warning.
On the system package, `/usr/bin/agtermctl integration omarchy status` lets you check this even when a local CLI comes first on PATH.

If you run `omarchy refresh hyprland` (`omarchy-refresh-hyprland`), Omarchy overwrites `hyprland.lua` and saves the previous version as `hyprland.lua.bak.<timestamp>`.
The refresh removes the marked include, so `status` reports `incomplete` and Super+C can interrupt a terminal command again.
Run `agtermctl integration omarchy enable` again to restore the include.

`status` checks the files on disk.
After Hyprland reloads, `hyprctl clients -j` should show `terminal` or `terminal*` in the tags for `io.github.melonamin.agterm`.

## Opt-in Omarchy keymap

The `omarchy` profile adds the tmux and Herdr shortcuts Omarchy users already use.
It is bundled as a resource. Run these commands as your desktop user to preview, enable, or remove it.

```sh
agtermctl integration install keymap --profile omarchy --dry-run
agtermctl integration install keymap --profile omarchy
agtermctl integration uninstall keymap --profile omarchy
```

The commands work offline and use the configured keymap directory for the CLI's build configuration,
including Debug settings when applicable. Use `--config-dir DIR` on both commands to target a specific directory.
They preserve user mappings outside the managed block.
Before replacing an existing keymap, they make an independent byte copy in a sibling `*.omarchy-*.bak`.
They check that the backup still contains the original bytes in an independent file before publication.
If uninstalling a pristine keymap created by the installer, they rename it to the backup path.
If the keymap is a symlink, they update and back up its regular file target.
Replacements are atomic. The commands check for changes to the keymap and re-resolve its directory immediately before renaming.
An editor save or a symlink change between that check and the rename can still race with the command.
Your own `map` lines take precedence for the same action. The installer reports new Linux shortcut
conflicts before writing. Use **Settings ▸ Key Mapping ▸ Reload** after enabling or removing the profile.
Keep the matching release's `agtermctl` on the desktop session's `PATH` for shortcuts backed by control commands.

Press **Ctrl+Space**, release it, then press the second key shown as `Leader, …`.
A tmux window or Herdr tab corresponds to an agterm session. A tmux session or Herdr workspace
corresponds to an agterm workspace.

| Shortcut | agterm action |
| --- | --- |
| Leader, H / V | Show a top/bottom or left/right split |
| Ctrl+Alt+Left / Right or Leader, Left / Right | Focus the left or right pane |
| Leader, Up / Down | Focus the upper or lower pane |
| Leader, `;` / Z | Focus the other pane / toggle terminal zoom |
| Ctrl+Alt+Shift+Arrow | Move the split divider by five percentage points |
| Leader, C / R / K | Create, rename, or close the current session |
| Leader, P / N | Previous or next session |
| Alt+1–9 or Leader, 1–9 | Select a session by its position in the current window's navigable list |
| Alt+Shift+Left / Right | Move the active session earlier or later in its workspace |
| Leader, Shift+C / Shift+R / Shift+K | Create, rename, or remove the current workspace |
| Leader, Shift+P / Shift+N | Previous or next workspace |
| Leader, Q | Reload the keymap |

### Omarchy bindings left unmapped

| Omarchy shortcut | Reason |
| --- | --- |
| Alt+Enter / Alt+Shift+Enter | Pi uses Alt+Enter to queue a follow-up. The Omarchy Ghostty layer sends CSI-u on Alt+Shift+Enter. Use Leader, H / V for splits. |
| Alt+Left / Right / Up / Down | Pi uses these for word movement, queued messages, and model reordering. Use the P / N leader sequences for navigation. |
| Ctrl+Alt+Up / Down | The shared keymap parser assigns these to upstream attention defaults. Use Leader, Up / Down for vertical focus. |
| Leader, X / Alt+Escape | The keymap has no close-focused-pane action. `session split close` always targets the secondary pane. Escape is reserved for cancelling a leader. |
| Leader, Ctrl+Arrow, or Leader, Shift+O | No resize mode or pane-rename action. Direct divider movement is available above. |
| Leader, `?`, D, `[`, or copy-mode V / Y | The tmux/Herdr help popup, detach, and vi copy mode have no equivalent keymap action. agterm has its own shortcut viewer, selection, and scrollback tools. |
| Ctrl+B or Leader, Ctrl+Space | The profile uses Ctrl+Space as its sole leader. Ctrl+B remains available to the terminal, and the keymap has no send-prefix action. |

The profile leaves Hyprland's Super+arrows, Super+number, Super+Tab, Alt+Tab and Ctrl+Alt+Tab families
with the compositor. Omarchy's Fcitx handler passes Ctrl+Space through to the focused client.
The profile keeps agterm's Ctrl+Shift+T/Q/W defaults for creating and closing sessions and creating
workspaces. Ctrl+Tab, Ctrl+1/2, and Ctrl+PageUp/PageDown also remain available.

Sources at Omarchy `fa3c833238fa55042d6f10a4d59d33d51aea6381`.
[tmux config][omarchy-profile-tmux], [Herdr config][omarchy-profile-herdr], [Herdr shortcut menu][omarchy-profile-menu],
[Hyprland bindings][omarchy-profile-hypr], [Pi shortcut discussion][omarchy-profile-pi].

[omarchy-profile-tmux]: https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/config/tmux/tmux.conf
[omarchy-profile-herdr]: https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/config/herdr/config.toml
[omarchy-profile-menu]: https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/bin/omarchy-menu-herdr-keybindings
[omarchy-profile-hypr]: https://github.com/omacom/omarchy/tree/fa3c833238fa55042d6f10a4d59d33d51aea6381/default/hypr/bindings
[omarchy-profile-pi]: https://github.com/omacom/omarchy/discussions/14576

## Omarchy layout presets

The [Omarchy layout presets](../../cookbook/omarchy-layout-presets/) bring Omarchy's terminal workflows to agterm.
Source the recipe in Bash or zsh to use the functions in that shell.

| Omarchy tmux function | agterm preset | agterm layout |
| --- | --- | --- |
| `tdl AGENT [SECOND_AGENT]` | `agterm_tdl AGENT [SECOND_AGENT]` | `$EDITOR .` above a shell, plus one session per agent. |
| `tds` | `agterm_tds` | Neovim above a shell, plus sessions for `hunk diff --watch` and OpenCode. |
| `tdlm AGENT [SECOND_AGENT]` | `agterm_tdlm AGENT [SECOND_AGENT]` | One development layout per immediate non-hidden subdirectory, with rows named by project. |
| `tsl COUNT COMMAND` | `agterm_tsl COUNT COMMAND [ARG ...]` | One session per agent or command instance. |

The sessions open in the caller's workspace.
Each editor shares its session with the shell through a top/bottom split.
agterm selects each new session to start its program, then returns to the first editor or agent.
Use `agterm_tsl COUNT -- EXECUTABLE [ARG ...]` for a literal executable path with optional arguments.
Use the sidebar to switch to the other sessions.
See the [Omarchy terminal manual at `fa3c8332`](https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/manual/15-terminal.md#tmux-layout-functions).

## Rendering

The Omarchy build requires desktop OpenGL 4.3 or newer for terminal rendering.
On a fresh launch, agterm checks a GTK terminal GL context before restoring windows or running launch hooks.
If the context is unavailable, fails to become current, or reports an older version (such as OpenGL 4.2 on some virgl VMs),
agterm logs the reason and restarts once with `LIBGL_ALWAYS_SOFTWARE=1`.
After a terminal draws, the notice confirms software rendering if the active renderer reports a recognized software driver.
If a driver ignores the Mesa setting, agterm reports that software rendering was requested.

On Mesa 26.3.1 with affected GTK builds, the packaged launcher retries GTK's failed
EGL window-config query for desktop OpenGL before agterm decides whether to restart.
To check whether the system GTK or Mesa fix works, start a fresh app process with both retries disabled:

```bash
AGTERM_DISABLE_EGL_COMPAT=1 AGTERM_DISABLE_GL_FALLBACK=1 "$HOME/.local/bin/agterm-linux"
```

Track the removal of this retry in [#485](https://github.com/alexandru-savinov/agterm-omarchy/issues/485).

If a VM reports an OpenGL context error, including `No EGL configuration available`, you can try
Mesa software rendering for agterm.
Save work and quit agterm completely through its normal quit flow; quitting can end ordinary shells
and foreground commands.
Wait for the app to exit.
A second launcher invocation or New Window activates the existing process and keeps its renderer
environment.

From another terminal, start a fresh app process with a one-shot setting:

```bash
LIBGL_ALWAYS_SOFTWARE=1 "$HOME/.local/bin/agterm-linux"
```

To retain software rendering for command-line and desktop-menu launches across reinstalls:

```bash
mise exec swift@6.3.2 -- scripts/install-linux.sh --software-rendering
# Return to the normal inherited renderer environment:
mise exec swift@6.3.2 -- scripts/install-linux.sh --default-rendering
```

The renderer options belong to `scripts/install-linux.sh` and take effect on the next fresh app process.
These commands reinstall from this checkout; add `--no-build` to use its existing Release build.
Without either renderer option, reinstalling preserves the prior selection; new installations use the
normal inherited environment.
An invalid stored selection requires one of the explicit renderer flags.
The installer stores `software` or `default` as data in the payload's `share/agterm/RENDERER` file.
Only the app wrapper reads this file; the `agtermctl` helper and compositor/global settings are unchanged.
Software mode overrides an inherited `LIBGL_ALWAYS_SOFTWARE=0` for the app launch; default mode leaves
the caller's value untouched, including an explicit one-shot override.
For child processes, the packaged wrapper's software override is replaced with the caller's previous
value, or removed if the caller had none.
A caller-supplied one-shot value can therefore reach those children.
A root-owned system package, such as the planned Omarchy package, has no writable marker: set
`LIBGL_ALWAYS_SOFTWARE=1` in the session environment (for example in `~/.config/uwsm/env`) instead.

The automatic restart is available on the initial startup check and preserves the desktop launcher's activation tokens.
A launcher that forwards its request to a running instance skips the OpenGL startup check.
The "Terminal rendering needs OpenGL" notice points to the manual setting when the context fails again,
when software rendering was already requested, when automatic fallback is disabled, or when a launch
uses an inherited `WAYLAND_SOCKET` connection.
Context failures after startup also use that notice and keep existing sessions running.
The automatic restart preserves the caller's renderer environment for panes, hooks and other children.

## Verification

Provision the test tools with `--with-ui-tests` as described above.
From the repository root, select the same Swift and compatibility-library environment as the build helpers:

```bash
source linux/swift-env.sh
"${SWIFT_COMMAND[@]}" --version  # Swift 6.3.2 is required.
"${SWIFT_COMMAND[@]}" test --package-path agtermCore --no-parallel
"${SWIFT_COMMAND[@]}" test --package-path agterm-linux --no-parallel
"${SWIFT_COMMAND[@]}" build --package-path agterm-linux
scripts/test-linux-ui.sh
```

The explicit build creates the Debug app and CLI used by the accessibility runner's defaults.
The runner checks `dbus-run-session`, `dbus-send`, `openbox`, `xdotool`, `xvfb-run`, Python and the
GObject/AT-SPI bindings, and uses a private HOME, runtime directory, state, socket, D-Bus session and X11 display.
It does not establish native Wayland acceptance.

#### Manual check: desktop notification banner

The `notification-banner` accessibility scenario is in neither the runner's default list nor CI, because it
needs a real notification daemon driven by `makoctl` (Omarchy's mako), which the private Xvfb session lacks.
It is a manual check: after the Debug build above, run it from a terminal inside the dedicated Hyprland test
desktop described in the next section, where mako owns the session's notifications:

```bash
AGTERM_ATSPI_SCENARIO=notification-banner python3 agterm-linux/tests/atspi_smoke.py
```

It posts and invokes a real desktop banner, so expect one to appear. It passes only when it prints
`OK: real desktop banner suppresses, delivers, and reopens its source window` and exits 0.

### Native Wayland test environment

Run native acceptance on a dedicated Hyprland test desktop without another agterm instance using the
same runtime directory, or through a reviewed operator that isolates the frontend's generated runtime files.
The known shared generated-config path collision is tracked in [#124](https://github.com/alexandru-savinov/agterm-omarchy/issues/124)
and the proposed application fix in [#126](https://github.com/alexandru-savinov/agterm-omarchy/issues/126).
`AGTERM_STATE_DIR` alone does not isolate those Ghostty files.
The raw `test-omarchy.sh` creates separate HOME/config/state/socket paths but retains the desktop's
`XDG_RUNTIME_DIR` and session bus, so it needs the same dedicated-environment or reviewed-operator condition.
Simply changing `XDG_RUNTIME_DIR` can also break Wayland/compositor access; the recorded native acceptance
used an external adapter with a private frontend runtime and an explicit route to the existing Wayland socket.
That adapter did not fix the application source.

The native harness needs `hyprctl`, `grim`, `magick` and Python, plus `WAYLAND_DISPLAY` and
`HYPRLAND_INSTANCE_SIGNATURE` from a terminal inside that test desktop.
It focuses windows and sends test input; run it while the test desktop is available for that purpose.
It supports both legacy and Lua-based Hyprland dispatch commands.

To test the installed Release payload in that environment, select its app and CLI wrappers explicitly:

```bash
AGTERM_TEST_BIN="$HOME/.local/bin/agterm-linux" \
AGTERM_TEST_CTL="$HOME/.local/bin/agtermctl" \
scripts/test-omarchy.sh
```

For a custom installation prefix, replace both paths with that prefix's `bin` paths.
The wrappers select the installed payload's libraries, resources and bundled zmx.
Without these overrides the harness tests `agterm-linux/.build/debug/AgtermLinux` and
`agterm-linux/.build/debug/agtermctl-linux`; installing Release alone does not create those Debug products.
On software-rendered VMs, the installed wrapper's saved renderer selection applies, or prefix the test
command with `LIBGL_ALWAYS_SOFTWARE=1` for a one-shot override.
Control transcripts, screenshots and result/cleanup identities go under `artifacts/omarchy-<timestamp>`;
`AGTERM_OMARCHY_ARTIFACTS` may name another empty output directory.
Record the tested source, archive and harness identities with the results.

### Live mode

Live sessions retain upstream's requirement that the account's login shell is **zsh**, as reported by
its password database.
Installing zsh or setting `SHELL` alone does not select it; the installer does not change the account's login shell.
On Omarchy's default bash account, fresh shells and command restore work, while Live mode reports its
zsh prerequisite and falls back to fresh shells.
The recorded native acceptance used a process-local zsh fixture while preserving the actual bash account;
that result does not establish default-bash Live support.

For a test account already configured with zsh, use the same dedicated environment and installed paths:

```bash
AGTERM_TEST_BIN="$HOME/.local/bin/agterm-linux" \
AGTERM_TEST_CTL="$HOME/.local/bin/agtermctl" \
AGTERM_TEST_RESTORE_MODE=live scripts/test-omarchy.sh
```

This variant checks shell PID continuity across a frontend restart and test-backend cleanup.
A development launch through `scripts/run-linux.sh` builds Debug by default and has the same generated-runtime
isolation requirement when another instance exists.
For manual control commands, pass `--socket` after the subcommand to select the intended instance;
the CLI does not automatically consume `AGTERM_SOCKET`.

### Distribution notices

Staging retains the repository MIT license and pinned Ghostty/Swift component notices under
`share/licenses/agterm/`, including immutable source URLs, notice hashes and copied-library hashes.
Missing or stale Ghostty cache notices are rejected before reuse.
See [the notice profile and remaining distribution review](notices/README.md) before publication;
these component copies do not establish complete transitive attribution or qualify a new archive for release.
