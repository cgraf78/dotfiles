# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

merge() (
  [[ ${DOTFILES_KEEP_SESSIONS:-0} != 1 ]] || return 0
  _herdr_target || return 0
  local target=$REPLY binary public ds_command usage version
  public=$(type -P hc) || return 0
  binary=$(readlink "$public") || return 0
  # Only the installer-owned payload may replace a live server. In particular,
  # a bundled desktop Core and a separately installed hc are ineligible.
  [[ $binary == /*/herdrdev/herdr-core/herdr-core && -f $binary &&
    ! -L $binary && -O $binary && -x $binary ]] || return 0
  # Use the receipt for the exact installed bytes. A failed or deferred
  # download cannot activate a staging executable.
  _hc_core_verified "$binary" && _santa_allows "$binary" || return 0
  version=$REPLY
  _hc_core_channel "$target" || return 0
  # If a channel change was deferred or unavailable, the old verified
  # executable can remain installed. Do not activate that opposite channel.
  if [[ $REPLY == followcat ]]; then
    [[ $version == *-followcat.* ]] || return 0
  else
    [[ $version != *-followcat.* ]] || return 0
  fi
  ds_command=$(type -P ds) || return 0
  # An offline dependency refresh can retain a ds that predates this action.
  usage=$("$ds_command" --help 2>/dev/null) || return 0
  [[ $usage == *--restart-older* ]] || return 0

  # ds owns verified live session discovery and the graceful Core handoff.
  # Run after dependency installation on every update, so a deferred upgrade
  # converges too. ds does nothing to an equal or newer running version.
  if [[ $usage == *--switch-channel* ]]; then
    "$ds_command" --mux hc --restart-older "$binary" --switch-channel
  elif [[ $version != *-followcat.* ]]; then
    "$ds_command" --mux hc --restart-older "$binary"
  else
    dot_hook_warn '  Core: update ds before activating the followcat release'
    return 1
  fi
)
