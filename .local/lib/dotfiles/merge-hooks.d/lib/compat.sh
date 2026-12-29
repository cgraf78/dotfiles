# shellcheck shell=bash
# Client-owned hook helpers. Every implementation below is either client policy
# or a thin adapter to the standalone hook API; no standalone private function
# is imported.

dot_hook_source merge-hooks.d/lib/managed-block.sh || return
dot_hook_source merge-hooks.d/lib/windows.sh || return
dot_hook_source merge-hooks.d/lib/agent-playbooks.sh || return
dot_hook_source merge-hooks.d/lib/shdeps-assets.sh || return

# Fail when FOLDER cannot be listed, or when it, a group in it or a file that it
# should give is a link to nothing. The family helpers list only files that
# exist, so without this the settings of such a source would count as removed, and
# vanish without a word. No folder at all means no sources. Args: folder, suffix...
_dot_family_sources_resolve() {
  local folder=$1 suffix file
  local -a links=("${1%/*}" "$1" "$1"/*.replace)
  shift

  # A closed parent hides the folder itself.
  for file in "${folder%/*}" "$folder" "$folder"/*.replace; do
    [[ -d $file ]] || continue
    [[ -r $file && -x $file ]] && continue
    dot_hook_warn "    warning: source folder cannot be read: $file; settings left unchanged until its permissions are fixed"
    return 1
  done
  for suffix in "$@"; do
    links+=("$folder"/*."$suffix" "$folder"/*.replace/*."$suffix")
  done
  for file in "${links[@]}"; do
    [[ -L $file && ! -e $file ]] || continue
    dot_hook_warn "    warning: source is a link to nothing: $file; settings left unchanged, restore its target or delete the link"
    return 1
  done
}

_dot_tool_command_present() {
  command -v "$1" >/dev/null 2>&1
}

_dot_tool_path_exists() {
  [[ -e $1 ]]
}

_dot_tool_any_command() {
  local command_name
  for command_name in "$@"; do
    _dot_tool_command_present "$command_name" && return 0
  done
  return 1
}

_dot_tool_any_path() {
  local path
  for path in "$@"; do
    _dot_tool_path_exists "$path" && return 0
  done
  return 1
}

# Run a command for at most SECONDS: a dead socket, a stopped server or a stalled
# fetch must not hold up `dot update`, which gives a hook no deadline of its own.
# Returns 124 at the deadline and 125 without a supervisor.
_dot_bound() {
  local seconds=$1
  shift
  if [[ ${DOT_RUN_BOUNDED:-} == /* && -x $DOT_RUN_BOUNDED ]]; then
    "$DOT_RUN_BOUNDED" "$seconds" "$@"
  elif command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  else
    return 125
  fi
}

# Compare configuration payloads byte-exact. `cmp` answers in under a
# millisecond; the git hash-object fallback keeps minimal systems without
# cmp or diffutils on the exact same verdicts. Exit status is normalized
# to 0 (equal) or 1 (different or unreadable) on both paths so callers
# never observe cmp's distinct trouble code. Leading-dash spellings take
# a `./` prefix instead of `--` because BSD cmp predates end-of-options.
dot_config_files_equal() {
  local left=$1 right=$2 status left_hash right_hash

  if command -v cmp >/dev/null 2>&1; then
    case $left in -*) left=./$left ;; esac
    case $right in -*) right=./$right ;; esac
    cmp -s "$left" "$right" 2>/dev/null
    status=$?
    ((status == 0)) && return 0
    return 1
  fi

  left_hash=$(git hash-object --no-filters -- "$1" 2>/dev/null) || return 1
  right_hash=$(git hash-object --no-filters -- "$2" 2>/dev/null) || return 1
  [[ "$left_hash" == "$right_hash" ]]
}

# Install merged output TMP over DST, a file that its owner or a program also
# writes. SNAPSHOT is the copy of DST the merge read, or empty when there was no
# DST. Comparing with it rather than with the live file matters: an edit saved
# during the merge makes the two differ, and the old content would go back over
# it although the merge had nothing to change. The second look at DST leaves only
# the moment of the rename, and the file is never absent. TMP is always consumed.
_dot_commit_merged() {
  local tmp=$1 dst=$2 snapshot=$3 untouched=0

  if [[ -z $snapshot ]]; then
    [[ -e $dst ]] || untouched=1
  elif dot_config_files_equal "$tmp" "$snapshot"; then
    rm -f "$tmp"
    return 0
  elif dot_config_files_equal "$dst" "$snapshot"; then
    untouched=1
  fi

  if ((untouched)); then
    dot_commit_tmp "$tmp" "$dst" && return 0
    dot_hook_warn "    warning: cannot install ${dst/#"$HOME"/\~}"
  else
    dot_hook_warn "    warning: ${dst/#"$HOME"/\~} changed during the merge; left as it is until the next update"
  fi
  rm -f "$tmp"
  return 1
}

# Set REPLY to the first home directory in `dscl -read ... NFSHomeDirectory`
# output. dscl puts every value of an attribute on one line separated by
# spaces, and macOS gives root two (`/var/root /private/var/root`), so the
# whole line is not a path. A value that itself contains a space is printed
# on its own indented line after a bare `NFSHomeDirectory:` instead.
#
# The doctor runtime cannot load merge-hook code, so doctor.d/lib/compat.sh
# carries the same definition; a core test keeps the two identical.
_dot_dscl_home() {
  local entry=$1 value

  REPLY=
  case "$entry" in
    "NFSHomeDirectory: "*)
      value=${entry#NFSHomeDirectory: }
      REPLY=${value%% *}
      ;;
    "NFSHomeDirectory:"$'\n'" "*)
      value=${entry#NFSHomeDirectory:$'\n' }
      REPLY=${value%%$'\n'*}
      ;;
  esac
  [[ -n "$REPLY" ]]
}

_dot_account_home() {
  local account entry name _password _uid _gid _gecos home _shell
  local candidate id_command="" getent_command=""

  REPLY=
  for candidate in \
    /data/data/com.termux/files/usr/bin/id \
    /usr/bin/id \
    /bin/id; do
    [[ -x "$candidate" ]] || continue
    id_command=$candidate
    break
  done
  [[ -n "$id_command" ]] || return 1
  account=$("$id_command" -un 2>/dev/null) || return 1
  case "$account" in
    "" | *[!A-Za-z0-9._-]*) return 1 ;;
  esac

  # Account authority must not come from a caller-controlled HOME or PATH.
  for candidate in \
    /usr/bin/getent \
    /bin/getent \
    /data/data/com.termux/files/usr/bin/getent; do
    [[ -x "$candidate" ]] || continue
    getent_command=$candidate
    break
  done
  if [[ -n "$getent_command" ]]; then
    entry=$("$getent_command" passwd "$account" 2>/dev/null) || entry=
    if IFS=: read -r name _password _uid _gid _gecos home _shell <<<"$entry" &&
      [[ "$name" == "$account" ]]; then
      REPLY=$home
    fi
  fi

  if [[ -z "$REPLY" &&
    "$id_command" == /data/data/com.termux/files/usr/bin/id &&
    -d /data/data/com.termux/files/home ]]; then
    REPLY=/data/data/com.termux/files/home
  fi

  if [[ -z "$REPLY" && -x /usr/bin/dscl ]]; then
    entry=$(/usr/bin/dscl /Search -read "/Users/$account" NFSHomeDirectory 2>/dev/null) || entry=
    _dot_dscl_home "$entry" || REPLY=
  fi

  if [[ -z "$REPLY" && -r /etc/passwd ]]; then
    while IFS=: read -r name _password _uid _gid _gecos home _shell; do
      [[ "$name" == "$account" ]] || continue
      REPLY=$home
      break
    done </etc/passwd
  fi

  [[ "$REPLY" == /* && -d "$REPLY" ]]
}

_dot_account_scoped_command() {
  local label="$1" command_name="$2" test_command="${3:-}"
  local account_home

  if [[ "${DOT_TEST:-0}" == "1" ]]; then
    if [[ -z "$test_command" || ! -x "$test_command" ]]; then
      dot_hook_warn "  warning: $label skipped: test $command_name is not configured"
      return 1
    fi
    REPLY="$test_command"
    return 0
  fi

  if ! _dot_account_home; then
    dot_hook_warn "  warning: $label skipped: account home could not be resolved"
    return 1
  fi
  account_home="$REPLY"
  if [[ ! -d "$HOME" || ! "$HOME" -ef "$account_home" ]]; then
    dot_hook_warn "  warning: $label skipped: HOME is not the account home: $HOME"
    return 1
  fi

  REPLY=$(command -v "$command_name" 2>/dev/null) || return 1
}

_dot_tool_platform() {
  local kernel

  if [[ -n ${WSL_DISTRO_NAME:-} || -n ${WSL_INTEROP:-} ]]; then
    printf '%s\n' WSL
    return
  fi

  kernel=$(uname -r 2>/dev/null) || kernel=''
  case ${kernel,,} in
    *microsoft*) printf '%s\n' WSL ;;
    *) uname -s ;;
  esac
}

# Logical application presence for base hooks. The public API deliberately
# exposes only literal command/path probes, so base's platform aliases stay
# here. Only base hook names belong in this table: overlay hooks probe their
# own tools with the literal helpers above (or the public `dot_tool_present`),
# so the base layer never has to know which applications an overlay manages.
_dot_tool_present() {
  local tool=$1 platform

  case $tool in
    agent-rules) _dot_tool_any_command agent-rules-sync ;;
    cron) _dot_tool_any_command crontab ;;
    gh-token) _dot_tool_any_path "$HOME/.config/gh" ;;
    github-transport) _dot_tool_any_command git ;;
    # The hook repairs the thin loaders, not Grok: a vendor block can outlive
    # both the command and ~/.grok, and must still be stripped.
    grok-rc) _dot_tool_any_path "$HOME/.zshrc" "$HOME/.bashrc" ;;
    ignore) _dot_tool_any_command rg fd fdfind ;;
    ssh) _dot_tool_any_command ssh ;;
    sshd) _dot_tool_any_command sshd ;;
    tmux) _dot_tool_any_command tmux ;;
    terminal)
      platform=$(_dot_tool_platform)
      [[ $platform == Darwin ]] || return 1
      _dot_tool_any_path /System/Applications/Utilities/Terminal.app /Applications/Utilities/Terminal.app
      ;;
    iterm2)
      platform=$(_dot_tool_platform)
      [[ $platform == Darwin ]] || return 1
      _dot_tool_any_path /Applications/iTerm.app "$HOME/Applications/iTerm.app"
      ;;
    karabiner)
      platform=$(_dot_tool_platform)
      [[ $platform == Darwin ]] || return 1
      _dot_tool_any_path \
        /Applications/Karabiner-Elements.app \
        "$HOME/Applications/Karabiner-Elements.app" \
        '/Library/Application Support/org.pqrs/Karabiner-Elements/bin/karabiner_cli'
      ;;
    wezterm)
      _dot_tool_any_command wezterm wezterm.exe && return 0
      platform=$(_dot_tool_platform)
      if [[ $platform == Darwin ]]; then
        _dot_tool_any_path /Applications/WezTerm.app "$HOME/Applications/WezTerm.app"
      elif [[ $platform == WSL ]]; then
        # The pinned Windows build deploys under %LOCALAPPDATA%, which
        # is not on PATH; accept the deployment itself as presence so
        # config sync keeps working once any older install is gone.
        dot_wsl_local_appdata 2>/dev/null || return 1
        _dot_tool_any_path "$REPLY/Programs/WezTerm/current/wezterm.exe"
      else
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
}

_merge_hook_mikefarah_yq() {
  local path_yq='' shdeps_yq='' yq_bin
  path_yq=$(command -v yq 2>/dev/null) || path_yq=''
  shdeps_yq=$HOME/.local/bin/yq
  for yq_bin in "$path_yq" "$shdeps_yq"; do
    [[ -n $yq_bin && -x $yq_bin ]] || continue
    if "$yq_bin" --version 2>/dev/null | grep -qi mikefarah; then
      printf '%s\n' "$yq_bin"
      return 0
    fi
  done
  return 1
}
