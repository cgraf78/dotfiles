# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

merge() (
  _herdr_target || return 0
  command -v hc-tui >/dev/null 2>&1 || return 0
  local config profile generation temporary
  dot_xdg_path config hc-tui/config.toml || return
  config=$REPLY
  # Settings owns the live, private Core TUI config after seeding. Never
  # replace an existing file, including one created by the client itself.
  [[ ! -e $config && ! -L $config ]] || return 0
  profile=$(command termnav asset-path examples/hc-tui.toml 2>/dev/null) || return 0
  [[ $profile == /* && -f $profile && -s $profile ]] || return 1
  [[ ! -L ${config%/*} ]] || return 1
  umask 077
  mkdir -p -- "${config%/*}" || return
  generation=$(dot_file_generation "$config") || return
  [[ ! -e $config && ! -L $config ]] || return 0
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  # This is a complete initial profile, with no legacy dispatch or plugins.
  printf '%s\n' 'onboarding = false' 'ui.sidebar_start_collapsed = true' \
    'ui.agent_panel_sort = "priority"' 'ui.status_indicators = "symbols"' \
    'ui.pane_borders = "always"' 'ui.toast.delivery = "herdr"' '' >"$temporary" || return
  cat -- "$profile" >>"$temporary" || return
  printf '\n%s\n' '[theme]' 'name = "terminal"' 'auto_switch = false' \
    '[theme.custom]' 'panel_bg = "#10243A"' 'surface0 = "#10243A"' >>"$temporary" || return
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Core TUI configuration initialized'
)
