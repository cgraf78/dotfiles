# shellcheck shell=bash
# Keep Atuin's shell widget, including how it edits or accepts a line. Only
# move the interactive search to a popup when this shell owns its pane.

_atuin_herdr_widget() {
  [[ ${TERM_PROGRAM:-} == herdr && ${HERDR_ENV:-} == 1 && -n ${HERDR_PANE_ID:-} ]] || return 0
  typeset -f __atuin_search_cmd >/dev/null || return 0
  # shellcheck disable=SC2329 # Called by Atuin's installed widget.
  __atuin_search_cmd() {
    local atuin_shell=bash query=${READLINE_LINE:-} rc=0
    if [[ -n ${ZSH_VERSION:-} ]]; then
      atuin_shell=zsh
      query=${BUFFER:-}
    fi
    _atuin_herdr_popup "$atuin_shell" "$query" "$@" || rc=$?
    # Only fall back if no popup was started, not after cancellation.
    if [[ $rc == 75 ]]; then
      ATUIN_SHELL=$atuin_shell ATUIN_QUERY=$query atuin search "$@" -i 3>&1 1>&2 2>&3 3>&-
    else
      return "$rc"
    fi
  }
}

# Run in a subshell so cleanup and interrupt traps never replace widget traps.
_atuin_herdr_popup() (
  local atuin_shell=$1 query=$2 executable plugin_root plugins request limit popup_pid
  shift 2
  [[ ${HERDR_SOCKET_PATH:-} == /* ]] || return 75
  executable=$(command -v atuin) && [[ $executable == /* ]] || return 75
  plugin_root=$(cd -P "$HOME/.local/lib/dotfiles/herdr-atuin" && pwd -P) || return 75
  herdr pane get "$HERDR_PANE_ID" 2>/dev/null |
    jq -e --arg pane "$HERDR_PANE_ID" \
      '.result.pane | .pane_id == $pane and .focused == true' >/dev/null 2>&1 || return 75

  local plugin=dotfiles.atuin
  plugins=$(herdr plugin list --plugin "$plugin" --json 2>/dev/null) || return 75
  if jq -e '.result.plugins == []' >/dev/null 2>&1 <<<"$plugins"; then
    herdr plugin link "$plugin_root" >/dev/null 2>&1 || return 75
  else
    # Honor a disabled plugin or a different link under the same ID.
    jq -e --arg root "$plugin_root" \
      'any(.result.plugins[]; .enabled and .plugin_root == $root)' \
      >/dev/null 2>&1 <<<"$plugins" || return 75
  fi

  request=$(mktemp -d) || return 75
  trap 'rm -f -- "$request/input" "$request/output" "$request/pid" "$request/done" "$request/done.tmp"; rmdir -- "$request"' EXIT
  trap 'exit 1' HUP INT TERM
  # NUL delimiters preserve arbitrary query text and separate arguments
  # without putting the query in Herdr's API request or evaluating it.
  printf '%s\0' "$executable" "$atuin_shell" "$query" "${ATUIN_SESSION:-}" "$@" \
    >"$request/input" || return 75
  herdr plugin pane open --plugin "$plugin" --entrypoint history --cwd "$PWD" \
    --env "PATH=$PATH" \
    --env "DOTFILES_ATUIN_REQUEST=$request" --env "DOTFILES_ATUIN_PANE=$HERDR_PANE_ID" \
    >/dev/null 2>&1 || return 75

  # An accepted API request doesn't prove Bash started, and Herdr can close
  # the popup before the program runs its EXIT trap.
  limit=$((SECONDS + 3))
  until [[ -s $request/pid || -f $request/done ]]; do
    ((SECONDS < limit)) || return 1
    sleep 0.05
  done
  if [[ ! -f $request/done ]]; then
    IFS= read -r popup_pid <"$request/pid" || return 1
    [[ $popup_pid == [1-9]* && $popup_pid != *[!0-9]* ]] || return 1
  fi
  limit=$((SECONDS + 600))
  until [[ -f $request/done ]]; do
    if ! kill -0 "$popup_pid" 2>/dev/null; then
      # Recheck after noticing exit, which can race with the done rename.
      [[ -f $request/done ]] && break
      return 1
    fi
    ((SECONDS < limit)) || return 1
    sleep 0.1
  done
  [[ $(cat "$request/done") == 0 ]] && cat "$request/output"
)
