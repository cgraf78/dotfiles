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

_hc_tui_version_at_least() {
  local reported=$1 patch=$2
  [[ $reported =~ ^hc-tui\ (0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(\+cgraf78\.nav\.[1-9][0-9]*)?$ ]] || return 1
  ((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] > 1 || (BASH_REMATCH[2] == 1 && BASH_REMATCH[3] >= patch)))
}

_hc_tui_profile_supported() {
  # The second Termnav profile uses the visible terminal ID setting added
  # in hc-tui 0.1.59. An offline update can leave the older binary installed.
  grep -Fqx -- '# termnav-hc-profile-v2' "$1" || return 0
  _hc_tui_version_at_least "$2" 59
}

_hc_tui_preferred_profile() {
  local stock=$1 chord=$2 header=$'\n[keys]\n' prefix suffix line key
  local -a settings=(
    'ui.tab_status_indicators = true'
    'ui.show_agent_labels_on_pane_borders = true'
    'ui.fold_idle_agents = true'
    'ui.sidebar_collapsed_mode = "rail"'
    'ui.compact_sidebar = true'
    'ui.sidebar_search_bar = true'
    'ui.space_identity_marks = "letter"'
  )
  local binding="toggle_split_direction = \"$chord\""
  # The Termnav asset owns navigation, while Dotfiles owns these presentation
  # preferences. Decorate only the known v2 profile structure; a future asset
  # that adds a setting or uses the chord wins rather than creating duplicates.
  [[ $'\n'$stock == *$'\n# termnav-hc-profile-v2\n'* && $stock == *"$header"* && $stock != *"$chord"* ]] || return 1
  prefix=${stock%%"$header"*}
  suffix=${stock#"$prefix$header"}
  [[ $suffix != *"$header"* ]] || return 1
  for line in "${settings[@]}" "$binding"; do
    key=${line%% =*}
    [[ $stock != *"${key#ui.}"* ]] || return 1
  done
  printf -v REPLY '%s\n' "$prefix" "${settings[@]}" '' '[keys]' "$binding"
  REPLY+=$suffix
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
  [[ $1 =~ ^hc-tui\ [0-9]+\.[0-9]+\.[0-9]+\+cgraf78\.nav\.[1-9][0-9]*$ ]]
}

_hc_tui_sync_stock_config() (
  local config=$1 stock=$2 preferred=$3 selected=$4 keys=$5 enabled=$6
  local generation contents='' matched prefix suffix candidate temporary
  [[ -f $config && -O $config && ! -L $config && ! -L ${config%/*} ]] || return 0
  [[ ! $config -ef ${config%/*/*}/herdr/config.toml ]] || return 0
  generation=$(dot_file_generation "$config") || return
  # Match both complete stock profile shapes. An edited preference or binding
  # belongs to Settings. The original prefix and theme blank lines survive.
  IFS= read -r -d '' contents <"$config" && return 0
  if [[ -n $preferred && $contents == *"$preferred"* ]]; then
    matched=$preferred
  elif [[ -n $stock && $contents == *"$stock"* ]]; then
    matched=$stock
  else
    return 0
  fi
  prefix=${contents%%"$matched"*}
  suffix=${contents#"$prefix$matched"}
  if [[ -n $keys && $suffix == "$keys"* ]]; then
    suffix=${suffix#"$keys"}
  fi
  # If a navigation asset is absent or changed, an unrecognized suffix fails
  # the stock comparison. Never strip a binding we cannot identify exactly.
  [[ $(printf '%s' "$prefix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_ui | sed '/^[[:space:]]*$/d')" &&
    $(printf '%s' "$suffix" | sed '/^[[:space:]]*$/d') == "$(_hc_tui_initial_theme | sed '/^[[:space:]]*$/d')" ]] || return 0
  candidate=$prefix$selected
  [[ $enabled == false ]] || candidate+=$keys
  candidate+=$suffix
  [[ $candidate != "$contents" ]] || return 0
  umask 077
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  printf '%s' "$candidate" >"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI stock profile synchronized'
)

# Say which verified program Santa does not allow: one that
# waits beside the installed one, or the installed one itself.
_hc_warn_refused() {
  local tool program version sha allowed opened
  local lock=$HOME/.config/shdeps/hooks.d/hc-stack-build.lock
  for tool in hc hc-tui; do
    _santa_window_opened "$tool"
    opened=$REPLY
    _hc_program "$tool" || continue
    for program in "${REPLY%/*}/waiting" "$REPLY"; do
      [[ -f ${program%/*}/.dotfiles-hc-build && -f $program ]] || continue
      allowed=0
      _santa_allows "$program" || allowed=$?
      # A user who approves it during this update needs another one to install it.
      ((allowed == 2)) || [[ $allowed$opened == 01 && $program == */waiting ]] || continue
      sha=$(_hc_sha "$program") || continue
      # The pin may have gone on to another version since.
      if [[ $tool == hc ]]; then
        _hc_core_verified "$program" || continue
        version=$REPLY
      else
        version=$(awk -v name="$tool" -v sha="$sha" '
          $1 == name && NF == 2 {version = $2}
          $1 == name && $4 == sha {found = 1}
          END {if (found) print version}' "$lock") || continue
      fi
      [[ -n $version ]] || continue
      if ((allowed)); then
        _santa_advice "$opened"
      else
        REPLY='it is approved, run dot update again'
      fi
      dot_hook_warn "$tool $version waits: $REPLY (SHA-256 $sha)"
      break
    done
  done
}

_hc_tui_sync_config() (
  _hc_program hc-tui || return 0
  # The configuration depends on its version, and asking it starts it.
  _santa_allows "$REPLY" || return 0
  local config profile navigation='' enabled=false generation temporary reported stock='' preferred='' selected keys=''
  local rotation_chord='prefix+f'
  dot_xdg_path config hc-tui/config.toml || return
  config=$REPLY
  profile=$(command termnav asset-path examples/hc-tui.toml 2>/dev/null) || return 0
  [[ $profile == /* && -f $profile && -s $profile ]] || return 1
  reported=$(command hc-tui --version 2>/dev/null) || reported=''
  _hc_tui_profile_supported "$profile" "$reported" || return 0
  IFS= read -r -d '' stock <"$profile" && return 1
  [[ -n $stock ]] || return 1
  selected=$stock
  if _hc_tui_preferred_profile "$stock" "$rotation_chord"; then
    preferred=$REPLY
  fi
  navigation=$(command termnav asset-path examples/hc-tui-navigation.toml 2>/dev/null) || navigation=''
  if [[ $navigation == /* && -f $navigation ]] && grep -Fqx '# termnav-hc-pane-navigation-v1' "$navigation"; then
    IFS= read -r -d '' keys <"$navigation" && return 1
    [[ -n $keys ]] || return 1
    if _hc_tui_navigation_supported "$reported"; then
      enabled=true
    fi
  fi
  # The tab indicators arrived in 0.1.64 and split rotation in 0.1.66.
  # Apply the tested set together only when supported and neither of the
  # enabled provider assets claims the chord. Recognize the earlier decorated
  # shape for stock migration even when it is no longer the selected one.
  if [[ -n $preferred && ($enabled == false || $keys != *"$rotation_chord"*) ]] &&
    _hc_tui_version_at_least "$reported" 66; then
    selected=$preferred
  fi
  # A seeded stock profile is eligible for a one-time compatible upgrade.
  # Settings owns every other existing file.
  if [[ -e $config || -L $config ]]; then
    _hc_tui_upgrade_initial_profile "$config" "$profile" || return
    _hc_tui_sync_stock_config "$config" "$stock" "$preferred" "$selected" "$keys" "$enabled" || return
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
  printf '%s' "$selected" >>"$temporary" || return
  if [[ $enabled == true ]]; then
    printf '%s' "$keys" >>"$temporary" || return
  fi
  _hc_tui_initial_theme >>"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI configuration initialized'
)

# Publish the verified installed bytes after configuration convergence. A
# hard link lets existing clients detect approval without scanning processes
# or signalling old executables, and keeps approved bytes available during
# graceful detach even if another update replaces the ordinary entry point.
_hc_tui_activate() (
  [[ ${DOTFILES_KEEP_SESSIONS:-0} != 1 ]] || return 0
  local target=$1 public launcher binary root active stage reported
  public=$(type -P hc-tui) || return 0
  launcher=$(readlink "$public") || return 0
  [[ $launcher == /*/followcat/hc-tui/launch && -f $launcher && ! -L $launcher && -O $launcher && -x $launcher ]] || return 0
  root=${launcher%/*}
  binary=$root/hc-tui
  active=$root/active/hc-tui
  [[ -d $root && ! -L $root && -O $root && -f $root/.dotfiles-hc-build && ! -L $root/.dotfiles-hc-build &&
    $(<"$root/.dotfiles-hc-build") == hc-tui && -f $binary && ! -L $binary && -O $binary && -x $binary ]] || return 0
  [[ ! -L ${active%/*} && ! -L $active && ! -d $active ]] || return 1
  [[ ! -f $active || ! $active -ef $binary ]] || return 0
  _hc_release_pin hc-tui "$target" "$HOME/.config/shdeps/hooks.d/hc-stack-build.lock" || return 0
  _hc_tui_navigation_supported "hc-tui $HC_PIN" || return 0
  _santa_allows "$binary" || return 0
  # Respect the launcher's config guard in the update environment before
  # approving the managed executable.
  reported=$("$public" --version 2>/dev/null) || return 0
  [[ $reported == "hc-tui $HC_PIN" ]] || return 0
  umask 077
  mkdir -p -- "${active%/*}" || return
  [[ -d ${active%/*} && ! -L ${active%/*} && -O ${active%/*} ]] || return 1
  stage=$(mktemp -d "${active%/*}/.activation.XXXXXX") || return
  trap 'rm -f -- "$stage/hc-tui"; rmdir -- "$stage"' EXIT
  ln -- "$binary" "$stage/hc-tui" || return
  _hc_sha_matches "$stage/hc-tui" "$HC_BINARY_SHA" || return 0
  _santa_allows "$stage/hc-tui" || return 0
  [[ $stage/hc-tui -ef $binary ]] || return 0
  reported=$("$stage/hc-tui" --version 2>/dev/null) || return 0
  [[ $reported == "hc-tui $HC_PIN" ]] || return 0
  mv -f -- "$stage/hc-tui" "$active" || return
  dot_hook_log "  Core TUI $HC_PIN approved for live client activation"
)

merge() (
  _herdr_target || return 0
  local target=$REPLY
  _hc_warn_refused
  _hc_tui_sync_config || return
  _hc_tui_activate "$target"
)
