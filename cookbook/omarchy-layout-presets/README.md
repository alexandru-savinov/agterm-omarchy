# Omarchy layout presets

Open Omarchy-style editor, shell, diff, and agent layouts in your agterm workspace.

Author: [@alexandru-savinov](https://github.com/alexandru-savinov), adapted from the [Omarchy layout functions](https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/default/bash/fns/tmux).

## What it does

The four functions bring Omarchy's tmux workflows to agterm.
Development layouts put an editor and a shell in one split session.
Agents and the live diff watcher open as additional sessions in the same workspace.

## Requirements

- agterm for Linux 0.24.0 or later and its matching `agtermctl`. That Linux release includes `session split --axis`.
- Bash or zsh to source the recipe, and Bash on the terminal host to start the programs.
- Your editor and agent binaries available on the new sessions' PATH. The square layout uses Neovim, Hunk, and OpenCode.

## Setup

From the repository checkout, run this in the agterm shell where you want the functions.

```bash
source ./cookbook/omarchy-layout-presets/presets.sh
```

Sourcing only defines functions in the current shell. Close that shell to unload them.
Set `AGTERMCTL` to a binary path if your `agtermctl` lives outside PATH.
The development layouts use the calling shell's `EDITOR` command, with `omarchy-launch-editor --inline` as the default.

## Usage

Run a preset from the project directory in a regular agterm session with terminal zoom off.

```bash
agterm_tdl c
agterm_tdl c cx
agterm_tds
agterm_tdlm a
agterm_tsl 4 cy
agterm_tsl 3 codex --model "my model"
agterm_tsl 1 -- "/path/to/my executable"
```

- `agterm_tdl AGENT [SECOND_AGENT]` opens `$EDITOR .` over a shell and one or two agent sessions.
- `agterm_tds` opens `nvim .` over a shell, plus `hunk diff --watch` and `opencode` sessions.
- `agterm_tdlm AGENT [SECOND_AGENT]` opens a development layout for each immediate non-hidden subdirectory, naming rows by project and selecting the first editor.
- `agterm_tsl COUNT COMMAND [ARG ...]` opens that many agent sessions and selects the first.
  Pass a quoted Bash command line to use operators, or a program followed by separate arguments.
- `agterm_tsl COUNT -- EXECUTABLE [ARG ...]` runs the literal executable with the given arguments.
  Use `--` for an executable path that contains spaces, including when it takes zero arguments.

The shortcuts use the same programs and options as Omarchy's aliases.
Use the full program name when you want its default approval behavior.
See the [pinned aliases](https://github.com/omacom/omarchy/blob/fa3c833238fa55042d6f10a4d59d33d51aea6381/default/bash/aliases).

| Shortcut | Program |
| --- | --- |
| `c` | `opencode --auto` |
| `cx` | `claude --permission-mode auto`, after clearing the terminal |
| `cy` | `codex --approve-for-me` |
| `a` | `omarchy-agent --inline` |

## How it works

Each new row is inserted before `$AGTERM_SESSION_ID` in the window named by `$AGTERM_WINDOW_ID`.
The session anchor resolves its current workspace even if the shell's `$AGTERM_WORKSPACE_ID` reflects an earlier location.
Every call uses `$AGTERM_SOCKET`, and programs start with `session new --command`.
Each creation selects the new row so GTK can start its program.
Once the layout is open, the recipe selects the first editor or agent by its returned ID.
The recipe rejects project paths containing ASCII control characters before creating any rows.

## Limits

Each agterm session has one primary pane and one optional split.
Use the sidebar to switch between the editor and shell, the agents, and the diff watcher.
Each invocation creates fresh rows.
If a control call fails, the recipe tries to reselect the invoking session and leaves any surviving rows open.
A short-lived command can exit and close its row before the recipe can split or select it.
If that happens, the recipe warns and continues opening the remaining rows, skipping the unavailable split or selection.
