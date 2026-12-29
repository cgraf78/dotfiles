# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

# Herdr's shell keybindings run a login shell that can reset PATH. Bind
# Termnav's portable command token to its resolved public executable. The
# executable is a POSIX shell word inside the profile's TOML basic string.
_herdr_render_keys() {
  local profile=$1 executable=$2 extra=${3:-} key_prefix='command = "' line matched=0
  local word="'${executable//\'/\'\\\'\'}'"
  word=${word//\\/\\\\}
  word=${word//\"/\\\"}
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$key_prefix"'termnav '* ]]; then
      line=$key_prefix$word' '${line#"$key_prefix"'termnav '}
      matched=1
    fi
    printf '%s\n' "$line" || return
    if [[ $line == '[keys]' && -n $extra ]]; then
      printf '%s\n' "$extra" || return
    fi
  done <"$profile"
  ((matched))
}

# A local contribution precedes the Termnav profile so top-level settings
# (such as onboarding) stay top-level. Native validation rejects TOML table
# collisions before publication rather than trying to rewrite a local file.
_herdr_render() {
  local local_config=$1 profile=$2 executable=$3
  printf '%s\n' "$_HERDR_CONFIG_MARKER" || return
  if [[ -e $local_config || -L $local_config ]]; then
    [[ -f $local_config && -r $local_config ]] && cat -- "$local_config" || return 1
  else
    printf 'onboarding = false\n' || return
  fi
  printf '\n' || return
  _herdr_render_keys "$profile" "$executable" "${4:-}"
}

# Settings rewrites name in place. Carry only that native scalar from our
# own simple table, never a host's local theme or the old RGB overlay.
# Add the Night Owl panel only when rendering the managed Terminal theme.
_herdr_render_theme() {
  local config=$1 probe=$2 marker='# dot-managed:herdr-theme-v1' default='"terminal"' name=''
  local navy='#10243A'
  if [[ -f $config && ! -L $config ]]; then
    name=$(awk -v marker="$marker" '
      $0 == marker {
        if ((getline) > 0 && $0 == "[theme]" && (getline) > 0 &&
            /^name = "[a-z0-9][a-z0-9-]*"$/) {
          name = $3
        }
      }
      END { if (name != "") print name }
    ' "$config") || return
  fi
  if [[ -n $name && $name != "$default" ]]; then
    # An older or newer Herdr can have a different set of built-ins.
    # Validate against the installed binary instead of maintaining a list.
    printf '[theme]\nname = %s\n' "$name" >"$probe" || return
    _herdr_check_config "$probe" || name=''
  fi
  name=${name:-$default}
  printf '\n%s\n[theme]\nname = %s\nauto_switch = false\n' "$marker" "$name" || return
  if [[ $name == "$default" ]]; then
    # Use the same shade for the strip and its inactive tab cells.
    printf '\n[theme.custom]\npanel_bg = "%s"\nsurface0 = "%s"\n' "$navy" "$navy"
  fi
}

_herdr_check_config() {
  # Native diagnostics can include literal values from a user's local.toml.
  HERDR_CONFIG_PATH="$1" "$HERDR_BINARY" config check >/dev/null 2>&1
}

# Try one insertion without editing the user's fragment. A native TOML
# duplicate rejects an explicit setting. The legacy toast switch can coexist
# with delivery, so test it independently before adding the canonical default.
_herdr_try_default() {
  local temporary=$1 before=$2 after=$3 key=$4 value=$5 legacy=$6 verify_type=$7
  local candidate="$before$key = $value$after"
  printf '%s\n' "$candidate" >"$temporary" || return 1
  _herdr_check_config "$temporary" || return 1
  if [[ -n $legacy ]]; then
    printf '%s%s = false%s\n' "$before" "$legacy" "$after" >"$temporary" || return 1
    _herdr_check_config "$temporary" || return 1
  fi
  if ((verify_type)); then
    # Text that merely looks like a TOML opening can be inside a string.
    # Adding an invalid enum there would not fail native validation.
    printf '%s%s = "__dotfiles_invalid__"%s\n' "$before" "$key" "$after" >"$temporary" || return 1
    _herdr_check_config "$temporary" && return 1
  fi
  REPLY=$candidate
}

# Within an existing UI table, try both legal relative toast key spellings.
_herdr_try_table_default() {
  local temporary=$1 before=$2 after=$3 key=$4 value=$5 legacy=$6
  _herdr_try_default "$temporary" "$before" "$after" "${key#ui.}" "$value" "${legacy#ui.}" 1 ||
    { [[ $key == ui.toast.* ]] &&
      _herdr_try_default "$temporary" "$before" "$after" "${key#ui.toast.}" "$value" "${legacy#ui.toast.}" 1; }
}

# Try a root dotted key first, then the matching explicit table or inline
# table. Herdr's native parser is the authority on each candidate, including
# table and key aliases. An explicit setting leaves the original text intact.
_herdr_add_default() {
  local base=$1 temporary=$2 key=$3 value=$4 legacy=${5:-} line remainder=$1
  local before='' after table_header='^[[:space:]]*\[[^[]'
  local inline_key='^[[:space:]]*[^#=]*(ui|toast|\\[uU])[^=]*='
  local inline_start inline_end lead inline_tail comma
  if _herdr_try_default "$temporary" "${base%%$'\n'*}"$'\n' $'\n'"${base#*$'\n'}" \
    "$key" "$value" "$legacy" 0; then
    return
  fi
  while [[ -n $remainder ]]; do
    line=${remainder%%$'\n'*}
    remainder=${remainder#"$line"}
    remainder=${remainder#$'\n'}
    after=$'\n'"$remainder"
    if [[ $line =~ $table_header ]]; then
      # Let native validation resolve the table name, including escaped
      # quoted keys, instead of interpreting TOML header syntax ourselves.
      _herdr_try_table_default "$temporary" "$before$line"$'\n' "$after" "$key" "$value" "$legacy" && return
    fi
    if [[ $line =~ $inline_key ]]; then
      inline_start=$before
      inline_tail=$line
      while [[ $inline_tail == *'{'* ]]; do
        lead=${inline_tail%%\{*}'{'
        inline_start+=$lead
        inline_tail=${inline_tail#"$lead"}
        comma=','
        [[ $inline_tail =~ ^[[:space:]]*\} ]] && comma=''
        inline_end="$comma$inline_tail$after"
        _herdr_try_table_default "$temporary" "$inline_start " "$inline_end" "$key" "$value" "$legacy" && return
      done
    fi
    before+="$line"$'\n'
  done
  REPLY=$base
}

_HERDR_ID_PLUGIN=pane-identity

# Use Herdr's registry and installer instead of editing plugin checkouts.
# Query offline so a stale or inherited live session cannot decide registry
# ownership. Status 2 preserves a deliberate opt-out; 3 is a first install
# that needs a one-time refresh for panes already open in the session; 4 leaves
# an install or repin to a later update.
_herdr_identity_plugin() (
  local config_home=$1
  local repo=Ghost-LZW/pane-identity ref=ab9271bfe428071aec1186ecd946bbf3cc0480e9 # v0.1.0
  local socket_dir inventory action git_vars var
  socket_dir=$(mktemp -d "${TMPDIR:-/tmp}/herdr-registry.XXXXXXXX") || return 1
  trap 'rmdir -- "$socket_dir"' EXIT
  # A Dot worker's temp path can exceed the Unix socket pathname limit.
  # A relative path can only resolve inside this private, empty directory.
  cd -P -- "$socket_dir" || return 1
  local -a offline=(env -u HERDR_SESSION -u HERDR_CONFIG_PATH -u HERDR_CLIENT_SOCKET_PATH
    "XDG_CONFIG_HOME=$config_home" "HERDR_SOCKET_PATH=./no-server.sock" "$HERDR_BINARY")
  inventory=$("${offline[@]}" plugin list --plugin "$_HERDR_ID_PLUGIN" --json 2>/dev/null) || return 1
  action=$(jq -er --arg repo "$repo" --arg pin "$ref" '
    .result.plugins |
    if . == [] then "first_install"
    elif type != "array" or length != 1 then empty
    else .[0] |
      if .source.kind != "github" or
          ((.source.owner + "/" + .source.repo) | ascii_downcase) != ($repo | ascii_downcase) or
          (.source.subdir // "") != "" then "foreign"
      elif .enabled != true then "disabled"
      elif .source.resolved_commit == $pin and .source.requested_ref == $pin and
          ((.warnings // []) | length) == 0 then "current"
      else "install"
      end
    end' <<<"$inventory") || return 1
  case $action in
    current) return 0 ;;
    disabled) return 2 ;;
    foreign)
      dot_hook_warn '  Herdr: keeping the user-managed Pane Identity plugin'
      return 2
      ;;
  esac

  # The plugin comes from GitHub, which an update from a release folder does
  # not have, and it runs in the sessions, which another caller wants kept.
  [[ -z ${SHDEPS_RELEASE_DIR:-} && ${DOTFILES_KEEP_SESSIONS:-0} != 1 ]] || return 4

  # Dot can run hooks with a repository in scope. Herdr's child git commands
  # must initialize and fetch their own checkout, never the caller's index.
  local -a clean_git=(env)
  git_vars=$(git -C "$PWD" rev-parse --local-env-vars) || return 1
  while IFS= read -r var; do
    [[ $var == GIT_* ]] && clean_git+=(-u "$var")
  done <<<"$git_vars"
  _dot_bound 45 "${clean_git[@]}" GIT_TERMINAL_PROMPT=0 "${offline[@]}" \
    plugin install "$repo" --ref "$ref" --yes >/dev/null 2>&1 || return 1
  inventory=$("${offline[@]}" plugin list --plugin "$_HERDR_ID_PLUGIN" --json 2>/dev/null) || return 1
  jq -e --arg pin "$ref" '
    .result.plugins | length == 1 and
    .[0].enabled == true and .[0].source.resolved_commit == $pin and .[0].source.requested_ref == $pin
  ' >/dev/null <<<"$inventory" || return 1
  [[ $action != first_install ]] || return 3
)

# Reload only through named local targets after publishing checked config.
# The server rereads its own config, so none of the caller's mux routing is
# used. A session can exit after listing or be too old to reload completely.
_herdr_reload_sessions() (
  local config_home=$1 refresh=$2 sessions names name response reload
  # See the tmux hook: the caller must not touch running sessions.
  if [[ ${DOTFILES_KEEP_SESSIONS:-0} == 1 ]]; then
    dot_hook_log '  Herdr: config not loaded into running sessions, as asked'
    return 0
  fi
  local -a cli=(env -u HERDR_SESSION -u HERDR_CONFIG_PATH -u HERDR_SOCKET_PATH -u HERDR_CLIENT_SOCKET_PATH
    "XDG_CONFIG_HOME=$config_home" "$HERDR_BINARY")
  if ! sessions=$(_dot_bound 5 "${cli[@]}" session list --json 2>/dev/null) ||
    ! names=$(jq -r '.sessions[] | select(.running == true) | .name' <<<"$sessions" 2>/dev/null); then
    dot_hook_warn '  Herdr: could not list sessions for config reload'
    return 0
  fi
  [[ -n $names ]] || return 0
  while IFS= read -r name; do
    [[ $name =~ ^[A-Za-z0-9._-]+$ && $name != . && $name != .. ]] || continue
    reload=failed
    if response=$(_dot_bound 5 "${cli[@]}" --session "$name" server reload-config 2>/dev/null); then
      reload=$(jq -r '.result.status // "failed"' <<<"$response" 2>/dev/null)
    fi
    case $reload in
      applied) ;;
      partial) dot_hook_warn "  Herdr: $name applied only part of the config reload" ;;
      *)
        dot_hook_warn "  Herdr: could not reload config for $name; retry with dot update -f"
        continue
        ;;
    esac
    if ((refresh)) &&
      ! _dot_bound 5 "${cli[@]}" --session "$name" plugin action invoke "$_HERDR_ID_PLUGIN.refresh" >/dev/null 2>&1; then
      dot_hook_warn "  Herdr: could not refresh pane IDs for $name"
    fi
  done <<<"$names"
)

merge() (
  _herdr_target || return 0

  local config generation profile temporary status local_config base theme candidate use_default=1
  local adoption='' fragment local_generation config_home plugin_status=0 refresh=0 opened
  _santa_window_opened herdr
  opened=$REPLY
  dot_xdg_path config herdr/config.toml || return
  config=$REPLY
  config_home=${config%/herdr/config.toml}
  _herdr_probe || {
    status=$?
    # Dot permits provider-disabled clients. An absent user-managed tool
    # belongs in doctor, not their update output. Shdeps reports its own
    # installation errors. A present, incompatible binary is different.
    ((status == _HERDR_MISSING)) && return 0
    # Its config needs its answers, and so stays until Santa lets it start.
    ((status == _HERDR_UNKNOWN)) && return 0
    if ((status == _HERDR_REFUSED)); then
      _santa_advice "$opened"
      dot_hook_warn "  Herdr: $HERDR_BINARY waits: $REPLY"
      return 0
    fi
    # An update from a release folder can leave an older Herdr in place on
    # purpose. Its config stays with it: the new one may not suit it.
    candidate=$REPLY
    if _herdr_left_in_place; then
      dot_hook_log "  Herdr: $REPLY and its config stay as they are; the pinned version is not in the release folder"
      return 0
    fi
    dot_hook_warn "  Herdr: $candidate"
    return 1
  }
  if ! _herdr_termnav_profile; then
    # Normal dependency refresh may keep a cached older Termnav release.
    dot_hook_warn '  Herdr: the Termnav Herdr profile is missing; use dot update -f to refresh now'
    return 0
  fi
  profile=$REPLY

  umask 077
  mkdir -p -- "${config%/*}" || return
  generation=$(dot_file_generation "$config") || {
    dot_hook_warn "  Herdr cannot safely update $config"
    return 1
  }
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"; if [[ -n $adoption ]]; then rm -f -- "$adoption"; fi' EXIT
  local_config="${config%/*}/local.toml"
  fragment=$local_config
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    if [[ ! -f $config || -L $config ]]; then
      dot_hook_warn "  Herdr cannot adopt a non-regular or symlinked config: $config"
      return 1
    fi
    local_generation=$(dot_file_generation "$local_config") || {
      dot_hook_warn "  Herdr cannot safely adopt settings into $local_config"
      return 1
    }
    dot_sibling_tmp_for "$local_config" || return
    adoption=$REPLY
    cat -- "$config" >"$adoption" || return
    # Identical files can be left by an interrupted adoption. Never guess
    # how to reconcile two distinct user configurations.
    if [[ -e $local_config || -L $local_config ]]; then
      if [[ ! -f $local_config || -L $local_config ]] || ! cmp -s "$adoption" "$local_config"; then
        dot_hook_warn "  Herdr cannot adopt $config over an existing $local_config"
        return 1
      fi
    fi
    fragment=$adoption
  fi
  if ! base=$(_herdr_render "$fragment" "$profile" "$HERDR_TERMNAV_BINARY"); then
    dot_hook_warn '  Herdr config could not be rendered; check local.toml and the installed Termnav profile'
    return 1
  fi
  # Treat the two chords as one contribution. Stock/older Herdr does not
  # recognize the actions, and an older Termnav profile still claims O for
  # worktrees. A native config check detects both cases without version gates.
  local copy_keys=$'copy_last_command_output = "prefix+o"\ncopy_last_n_command_outputs = "prefix+shift+o"'
  candidate=$(_herdr_render "$fragment" "$profile" "$HERDR_TERMNAV_BINARY" "$copy_keys") || return
  printf '%s\n' "$candidate" >"$temporary" || return
  if _herdr_check_config "$temporary"; then
    base=$candidate
  fi
  _herdr_add_default "$base" "$temporary" ui.sidebar_start_collapsed true
  # As in tmux, a new tab opens at once; prefix , names it later.
  _herdr_add_default "$REPLY" "$temporary" ui.prompt_new_tab_name false
  _herdr_add_default "$REPLY" "$temporary" ui.agent_panel_sort '"priority"'
  _herdr_add_default "$REPLY" "$temporary" ui.status_indicators '"symbols"'
  _herdr_add_default "$REPLY" "$temporary" ui.toast.delivery '"herdr"' ui.toast.enabled
  base=$REPLY
  printf '%s\n' "$base" >"$temporary" || return
  if _herdr_check_config "$temporary"; then
    _herdr_identity_plugin "$config_home" || plugin_status=$?
    if ((plugin_status != 2)); then
      # Keep the presentation steady across an offline or failed repin. An
      # explicit plugin opt-out and local UI overrides still take priority.
      _herdr_add_default "$base" "$temporary" ui.pane_borders '"always"'
      base=$REPLY
    fi
    if ((plugin_status == 1)); then
      dot_hook_warn '  Herdr: could not install the pinned Pane Identity plugin'
    elif ((plugin_status == 4)); then
      dot_hook_log '  Herdr: a later update installs the pinned Pane Identity plugin'
    fi
    # The native refresh action also resumes a paused plugin. Invoke it
    # only to initialize an installation without a previous registration.
    ((plugin_status != 3)) || refresh=1
  fi
  if [[ -f $fragment ]]; then
    # A TOML inline table is sealed. The native parser rejects this probe
    # if any local theme key or subtable already defines that namespace.
    # Ordinary UI settings pass. The probe itself is never published.
    printf 'theme = {}\n%s\n' "$base" >"$temporary" || return
    _herdr_check_config "$temporary" || use_default=0
  fi
  if ((use_default)); then
    if ! theme=$(_herdr_render_theme "$config" "$temporary"); then
      dot_hook_warn '  Herdr could not preserve the selected theme'
      return 1
    fi
    base+=$'\n'"$theme"
  fi
  printf '%s\n' "$base" >"$temporary" || return
  if ! _herdr_check_config "$temporary"; then
    if [[ -n $adoption ]]; then
      dot_hook_warn "  Herdr could not adopt $config; check for conflicts with managed settings (original retained)"
      return 1
    fi
    dot_hook_warn '  Herdr rejected the candidate configuration; check theme and local.toml syntax'
    return 1
  fi
  if [[ -f $config && ! -L $config ]] && cmp -s "$temporary" "$config"; then
    if ((refresh)) || [[ ${DOT_FORCE:-0} == 1 ]]; then
      _herdr_reload_sessions "$config_home" "$refresh"
    fi
    return 0
  fi
  if [[ -n $adoption ]]; then
    # Save the original before replacing it. The generation checks refuse
    # edits made while rendering, including a newly created local fragment.
    [[ $(dot_file_generation "$config") == "$generation" ]] || return 1
    if [[ -e $local_config || -L $local_config ]]; then
      [[ $(dot_file_generation "$local_config") == "$local_generation" ]] || return 1
    else
      dot_commit_tmp_if_generation "$adoption" "$local_config" "$local_generation" || return
    fi
  fi
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Herdr config checked'
  _herdr_reload_sessions "$config_home" "$refresh"
)
