#!/usr/bin/env bash
# Source in Bash or zsh to add the Omarchy layout presets.

_agterm_omarchy_context() {
    if [[ -z ${AGTERM_SOCKET:-} || -z ${AGTERM_SESSION_ID:-} || -z ${AGTERM_WINDOW_ID:-} ||
          $AGTERM_SESSION_ID == active || $AGTERM_WINDOW_ID == active ]]; then
        printf '%s\n' 'Run this preset from an agterm session with a socket and window ID.' >&2
        return 1
    fi
}

_agterm_omarchy_ctl() {
    "${AGTERMCTL:-agtermctl}" "$@" --window "$AGTERM_WINDOW_ID" --socket "$AGTERM_SOCKET"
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
    _agterm_omarchy_ctl session new --before "$AGTERM_SESSION_ID" --cwd "$1" \
        --name "$2" --no-select --command "bash -c $(_agterm_omarchy_quote "$3")"
}

_agterm_omarchy_layout() {
    local directory=$1 project=${1##*/} editor
    editor=$(_agterm_omarchy_new "$directory" "Editor · ${project:-/}" "$2") || return
    shift 2
    _agterm_omarchy_ctl session split on --axis horizontal --target "$editor" >/dev/null || return
    _agterm_omarchy_ctl session focus primary --target "$editor" >/dev/null || return
    while (( $# )); do
        _agterm_omarchy_new "$directory" "$1 · ${project:-/}" "$2" >/dev/null || return
        shift 2
    done
    printf '%s\n' "$editor"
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
    _agterm_omarchy_ctl session select --target "$editor" >/dev/null
}

agterm_tds() {
    if (( $# != 0 )); then
        printf '%s\n' 'Usage: agterm_tds' >&2
        return 2
    fi
    _agterm_omarchy_context || return
    local editor
    editor=$(_agterm_omarchy_layout "$PWD" 'nvim .' Diff 'hunk diff --watch' OpenCode opencode) || return
    _agterm_omarchy_ctl session select --target "$editor" >/dev/null
}

agterm_tdlm() (
    if [[ -z ${1:-} ]] || (( $# > 2 )); then
        printf '%s\n' 'Usage: agterm_tdlm AGENT [SECOND_AGENT]' >&2
        return 2
    fi
    _agterm_omarchy_context || return
    # A directory without child projects is also valid in zsh's default NOMATCH mode.
    if [[ -n ${ZSH_VERSION:-} ]]; then
        unsetopt nomatch globdots
    else
        shopt -u failglob dotglob
    fi
    local directory editor first=''
    for directory in "${PWD%/}"/*/; do
        [[ -d $directory ]] || continue
        editor=$(_agterm_omarchy_dev "${directory%/}" "$@") || return
        first=${first:-$editor}
    done
    if [[ -n $first ]]; then
        _agterm_omarchy_ctl session select --target "$first" >/dev/null
    fi
)

agterm_tsl() {
    local count=${1:-}
    if [[ ! $count =~ ^[1-9][0-9]*$ || -z ${2:-} ]] ||
        (( count <= 0 )) || [[ $((count)) != "$count" ]]; then
        printf '%s\n' 'Usage: agterm_tsl COUNT COMMAND [ARG ...]' >&2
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
    _agterm_omarchy_ctl session select --target "$first" >/dev/null
}
