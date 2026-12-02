#!/usr/bin/env bash
# Source in Bash or zsh to add the Omarchy layout presets.

_agterm_omarchy_context() {
    if [[ -z ${AGTERM_SOCKET:-} || -z ${AGTERM_SESSION_ID:-} || -z ${AGTERM_WINDOW_ID:-} ||
          $AGTERM_SESSION_ID == active || $AGTERM_WINDOW_ID == active ]]; then
        printf '%s\n' 'Run this preset from an agterm session with a socket and window ID.' >&2
        return 1
    fi
    _agterm_omarchy_check_cwd "$PWD"
}

_agterm_omarchy_check_cwd() {
    # Match the C0 and DEL characters TerminalText strips from a session cwd.
    local LC_ALL=C
    if [[ $1 == *[[:cntrl:]]* ]]; then
        printf 'Project path contains a control character: %q\n' "$1" >&2
        return 2
    fi
}

_agterm_omarchy_request() {
    "${AGTERMCTL:-agtermctl}" "$@" --window "$AGTERM_WINDOW_ID" --socket "$AGTERM_SOCKET"
}

_agterm_omarchy_restore() {
    _agterm_omarchy_request session select --target "$AGTERM_SESSION_ID" >/dev/null 2>&1 || true
    return "$1"
}

_agterm_omarchy_ctl() {
    _agterm_omarchy_request "$@" || _agterm_omarchy_restore "$?"
}

_agterm_omarchy_row_ctl() {
    local action=$1 target=$2 error exit_status
    shift 2
    [[ -n $target ]] || return 0
    if error=$(_agterm_omarchy_request session "$action" "$@" --target "$target" 2>&1 >/dev/null); then
        [[ -z $error ]] || printf '%s\n' "$error" >&2
        printf '%s\n' "$target"
        return
    else
        exit_status=$?
    fi
    if [[ $exit_status == 1 && ( $error == "error: no such session: $target" || $error == 'error: no such session' ) ]]; then
        printf 'Session %s closed before the preset could %s it.\n' "$target" "$action" >&2
        if [[ $action == select ]]; then
            _agterm_omarchy_restore 0
        fi
    else
        [[ -z $error ]] || printf '%s\n' "$error" >&2
        _agterm_omarchy_restore "$exit_status"
    fi
}

_agterm_omarchy_quote() {
    # Backslashes sit outside single quotes so the result also survives a Live fish pane.
    local word=$1 prefix
    while [[ $word == *[\'\\]* ]]; do
        prefix=${word%%[\'\\]*}
        word=${word#"$prefix"}
        printf "'%s'\\\\%s" "$prefix" "${word:0:1}"
        word=${word:1}
    done
    printf "'%s'" "$word"
}

_agterm_omarchy_agent() {
    local line arg
    case $1 in
        c)  line='opencode --auto' ;;
        cx) line='printf "\033[2J\033[3J\033[H" && exec claude --permission-mode auto' ;;
        cy) line='codex --approve-for-me' ;;
        a)  line='omarchy-agent --inline' ;;
        --) line='exec --' ;;
        *)
            if (( $# == 1 )); then
                printf '%s' "$1"
                return
            fi
            line=$(_agterm_omarchy_quote "$1")
            ;;
    esac
    shift
    for arg in "$@"; do
        line+=" $(_agterm_omarchy_quote "$arg")"
    done
    printf '%s' "$line"
}

_agterm_omarchy_new() {
    # The session anchor resolves its current workspace, even after a sidebar move.
    # Creation must select each row so GTK realizes its terminal and starts its command.
    _agterm_omarchy_ctl session new --before "$AGTERM_SESSION_ID" --cwd "$1" \
        --name "$2" --command "bash -c $(_agterm_omarchy_quote "$3")"
}

_agterm_omarchy_layout() {
    local directory=$1 project=${1##*/} editor
    editor=$(_agterm_omarchy_new "$directory" "Editor · ${project:-/}" "$2") || return
    shift 2
    # A blank result means the editor exited before splitting. The other rows can still open.
    editor=$(_agterm_omarchy_row_ctl split "$editor" on --axis horizontal) || return
    if [[ -n $editor ]]; then
        _agterm_omarchy_ctl session focus primary --target "$editor" >/dev/null || return
    fi
    while (( $# )); do
        _agterm_omarchy_new "$directory" "$1 · ${project:-/}" "$2" >/dev/null || return
        shift 2
    done
    if [[ -n $editor ]]; then
        printf '%s\n' "$editor"
    else
        _agterm_omarchy_restore 0
    fi
}

_agterm_omarchy_dev() {
    local directory=$1
    shift
    local -a agents
    agents=("Agent 1" "$(_agterm_omarchy_agent "$1")")
    if [[ -n ${2:-} ]]; then
        agents+=("Agent 2" "$(_agterm_omarchy_agent "$2")")
    fi
    _agterm_omarchy_layout "$directory" "${EDITOR:-omarchy-launch-editor --inline} ." "${agents[@]}"
}

agterm_tdl() {
    if [[ -z ${1:-} ]] || (( $# > 2 )); then
        printf '%s\n' 'Usage: agterm_tdl AGENT [SECOND_AGENT]' >&2
        return 2
    fi
    _agterm_omarchy_context || return
    local editor
    editor=$(_agterm_omarchy_dev "$PWD" "$@") || return
    _agterm_omarchy_row_ctl select "$editor" >/dev/null
}

agterm_tds() {
    if (( $# != 0 )); then
        printf '%s\n' 'Usage: agterm_tds' >&2
        return 2
    fi
    _agterm_omarchy_context || return
    local editor
    editor=$(_agterm_omarchy_layout "$PWD" 'nvim .' Diff 'hunk diff --watch' OpenCode opencode) || return
    _agterm_omarchy_row_ctl select "$editor" >/dev/null
}

agterm_tdlm() (
    if [[ -z ${1:-} ]] || (( $# > 2 )); then
        printf '%s\n' 'Usage: agterm_tdlm AGENT [SECOND_AGENT]' >&2
        return 2
    fi
    _agterm_omarchy_context || return
    # Enable globbing in this subshell and allow a directory with no child projects.
    if [[ -n ${ZSH_VERSION:-} ]]; then
        setopt glob
        unsetopt nomatch cshnullglob globdots
    else
        set +f
        shopt -u failglob dotglob
    fi
    local directory editor first=''
    local -a directories
    directories=()
    for directory in "${PWD%/}"/*/; do
        [[ -d $directory ]] || continue
        directory=${directory%/}
        _agterm_omarchy_check_cwd "$directory" || return
        directories+=("$directory")
    done
    # Bash 3.2 with nounset treats an empty array as unset.
    for directory in ${directories[@]+"${directories[@]}"}; do
        editor=$(_agterm_omarchy_dev "$directory" "$@") || return
        first=${first:-$editor}
    done
    _agterm_omarchy_row_ctl select "$first" >/dev/null
)

agterm_tsl() {
    local count=${1:-}
    if [[ ! $count =~ ^[1-9][0-9]*$ || -z ${2:-} ]] ||
        [[ $2 == -- && -z ${3:-} ]] ||
        (( count <= 0 )) || [[ $((count)) != "$count" ]]; then
        printf '%s\n' 'Usage: agterm_tsl COUNT COMMAND [ARG ...]' \
            '       agterm_tsl COUNT -- EXECUTABLE [ARG ...]' >&2
        return 2
    fi
    shift
    _agterm_omarchy_context || return
    local line project=${PWD##*/} first='' session i
    line=$(_agterm_omarchy_agent "$@")
    for ((i = 0; i < count; i++)); do
        session=$(_agterm_omarchy_new "$PWD" "Agent $((i + 1)) · ${project:-/}" "$line") || return
        first=${first:-$session}
    done
    _agterm_omarchy_row_ctl select "$first" >/dev/null
}
