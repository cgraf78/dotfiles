# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

_hc_tui_initial_ui() {
  printf '%s\n' 'onboarding = false' 'ui.sidebar_start_collapsed = true' \
    'ui.agent_panel_sort = "priority"' 'ui.status_indicators = "symbols"' \
    'ui.pane_borders = "always"' 'ui.toast.delivery = "herdr"' ''
}

_hc_tui_initial_theme() {
  printf '\n%s\n' '[theme]' 'name = "terminal"' 'auto_switch = false' \
    '[theme.custom]' 'panel_bg = "#10243A"' 'surface0 = "#10243A"'
}

_hc_tui_profile_supported() {
  # The second Termnav profile uses the visible terminal ID setting added
  # in hc-tui 0.1.59. An offline update can leave the older binary installed.
  grep -Fqx -- '# termnav-hc-profile-v2' "$1" || return 0
  local reported
  reported=$(command hc-tui --version 2>/dev/null) || return 1
  [[ $reported =~ ^hc-tui\ (0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(\+cgraf78\.nav\.[1-9][0-9]*)?$ ]] || return 1
  ((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] > 1 || (BASH_REMATCH[2] == 1 && BASH_REMATCH[3] >= 59)))
}

_hc_tui_upgrade_initial_profile() (
  local config=$1 profile=$2 generation contents prefix tail old suffix digest temporary
  local marker='# Optional followcat/hc-tui profile for Herdr Core. Merge into a separate'
  local LC_ALL=C
  grep -Fqx -- '# termnav-hc-profile-v2' "$profile" || return 0
  [[ -f $config && -O $config && ! -L $config && ! -L ${config%/*} ]] || return 0
  [[ ! $config -ef ${config%/*/*}/herdr/config.toml ]] || return 0
  generation=$(dot_file_generation "$config") || return
  # Read the whole text with its final newlines intact. A NUL would be an
  # invalid TOML file; leave that file to the owner's Settings interface.
  if IFS= read -r -d '' contents <"$config"; then
    return 0
  fi
  [[ $contents == *"$marker"* ]] || return 0
  prefix=${contents%%"$marker"*}
  tail=${contents#"$prefix"}
  old=$(printf '%s' "$tail" | sed -n '1,50p') || return
  old+=$'\n'
  [[ $tail == "$old"* ]] || return 0
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$old" | sha256sum) || return
  else
    digest=$(printf '%s' "$old" | shasum -a 256) || return
  fi
  # Migrate only the exact v1 asset and initial UI/theme, allowing Settings
  # to have inserted blank lines. A user edit anywhere keeps ownership of
  # the whole file, including custom bindings and theme. This is a one-time
  # compatibility migration, not a general config merge.
  [[ ${digest%% *} == ebb259c0cb62125020eb3d0ca6430874686e2b5235c2d22467c5917050a811d1 ]] || return 0
  suffix=${tail#"$old"}
  [[ $(printf '%s' "$prefix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_ui | sed '/^[[:space:]]*$/d')" &&
    $(printf '%s' "$suffix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_theme | sed '/^[[:space:]]*$/d')" ]] || return 0
  umask 077
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  printf '%s' "$prefix" >"$temporary" || return
  cat -- "$profile" >>"$temporary" || return
  printf '%s' "$suffix" >>"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI stock profile refreshed'
)

_hc_tui_navigation_supported() {
  local reported
  reported=$(command hc-tui --version 2>/dev/null) || return 1
  [[ $reported =~ ^hc-tui\ [0-9]+\.[0-9]+\.[0-9]+\+cgraf78\.nav\.[1-9][0-9]*$ ]]
}

_hc_tui_sync_navigation() (
  local config=$1 profile=$2 navigation=$3 enabled=$4
  local generation contents stock keys prefix suffix temporary
  [[ -f $config && -O $config && ! -L $config && ! -L ${config%/*} ]] || return 0
  [[ ! $config -ef ${config%/*/*}/herdr/config.toml ]] || return 0
  generation=$(dot_file_generation "$config") || return
  # Match the complete stock profile, not a comment that a user may have
  # retained in a customized config. Preserve the exact UI and theme bytes.
  if IFS= read -r -d '' contents <"$config" ||
    IFS= read -r -d '' stock <"$profile" ||
    IFS= read -r -d '' keys <"$navigation"; then
    return 0
  fi
  [[ -n $stock && -n $keys && $contents == *"$stock"* ]] || return 0
  prefix=${contents%%"$stock"*}
  suffix=${contents#"$prefix$stock"}
  if [[ $suffix == "$keys"* ]]; then
    [[ $enabled == false ]] || return 0
    suffix=${suffix#"$keys"}
  else
    [[ $enabled == true ]] || return 0
  fi
  [[ $(printf '%s' "$prefix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_ui | sed '/^[[:space:]]*$/d')" &&
    $(printf '%s' "$suffix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_theme | sed '/^[[:space:]]*$/d')" ]] || return 0
  umask 077
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  printf '%s' "$prefix$stock" >"$temporary" || return
  if [[ $enabled == true ]]; then
    printf '%s' "$keys" >>"$temporary" || return
  fi
  printf '%s' "$suffix" >>"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI stock navigation synchronized'
)

# Set REPLY to the program behind the command $1, which can be our launcher.
_hc_program() {
  local target
  REPLY=$(type -P "$1") || return
  target=$(readlink "$REPLY") || return 0
  [[ -f ${target%/*}/.dotfiles-hc-build ]] || return 0
  case $1 in
    hc) REPLY=${target%/*}/herdr-core ;;
    *) REPLY=${target%/*}/$1 ;;
  esac
}

# Say which pinned program Santa does not allow, see hc-stack-install.sh: one that
# waits beside the installed one, or the installed one itself.
_hc_warn_refused() {
  local tool program version sha allowed
  local lock=$HOME/.config/shdeps/hooks.d/hc-stack-build.lock
  for tool in hc hc-tui; do
    _hc_program "$tool" || continue
    for program in "${REPLY%/*}/waiting" "$REPLY"; do
      [[ -f ${program%/*}/.dotfiles-hc-build && -f $program ]] || continue
      allowed=0
      _santa_allows "$program" || allowed=$?
      ((allowed == 2)) || continue
      if command -v sha256sum >/dev/null 2>&1; then
        sha=$(sha256sum <"$program") || continue
      else
        sha=$(shasum -a 256 <"$program") || continue
      fi
      sha=${sha%%[[:space:]]*}
      # The pin may have gone on to another version since.
      version=$(awk -v name="$tool" -v sha="$sha" '
        $1 == name && NF == 2 {version = $2}
        $1 == name && $4 == sha {found = 1}
        END {if (found) print version}' "$lock") || continue
      [[ -n $version ]] || continue
      dot_hook_warn "$tool $version waits until you approve it in Santa (SHA-256 $sha)"
      break
    done
  done
}

merge() (
  _herdr_target || return 0
  _hc_warn_refused
  _hc_program hc-tui || return 0
  # The configuration depends on its version, and asking it starts it.
  _santa_allows "$REPLY" || return 0
  local config profile navigation='' enabled=false generation temporary
  dot_xdg_path config hc-tui/config.toml || return
  config=$REPLY
  profile=$(command termnav asset-path examples/hc-tui.toml 2>/dev/null) || return 0
  [[ $profile == /* && -f $profile && -s $profile ]] || return 1
  _hc_tui_profile_supported "$profile" || return 0
  navigation=$(command termnav asset-path examples/hc-tui-navigation.toml 2>/dev/null) || navigation=''
  if [[ $navigation != /* || ! -f $navigation ]] || ! grep -Fqx '# termnav-hc-pane-navigation-v1' "$navigation"; then
    navigation=''
  elif _hc_tui_navigation_supported; then
    enabled=true
  fi
  # A seeded stock profile is eligible for a one-time compatible upgrade.
  # Settings owns every other existing file.
  if [[ -e $config || -L $config ]]; then
    _hc_tui_upgrade_initial_profile "$config" "$profile" || return
    if [[ -n $navigation ]]; then
      _hc_tui_sync_navigation "$config" "$profile" "$navigation" "$enabled" || return
    fi
    return
  fi
  [[ ! -L ${config%/*} ]] || return 1
  umask 077
  mkdir -p -- "${config%/*}" || return
  generation=$(dot_file_generation "$config") || return
  [[ ! -e $config && ! -L $config ]] || return 0
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  # This is a complete initial profile, with no legacy dispatch or plugins.
  _hc_tui_initial_ui >"$temporary" || return
  cat -- "$profile" >>"$temporary" || return
  if [[ $enabled == true ]]; then
    cat -- "$navigation" >>"$temporary" || return
  fi
  _hc_tui_initial_theme >>"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI configuration initialized'
)
