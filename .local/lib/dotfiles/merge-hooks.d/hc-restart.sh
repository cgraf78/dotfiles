# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

merge() (
  [[ ${DOTFILES_KEEP_SESSIONS:-0} != 1 ]] || return 0
  _herdr_target || return 0
  local target=$REPLY binary public root marker ds_command usage
  public=$(type -P hc) || return 0
  binary=$(readlink "$public") || return 0
  # Only the installer-owned payload may replace a live server. In particular,
  # a bundled desktop Core and a separately installed hc are ineligible.
  [[ $binary == /*/herdrdev/herdr-core/herdr-core && -f $binary &&
    ! -L $binary && -O $binary && -x $binary ]] || return 0
  root=${binary%/*}
  marker=$root/.dotfiles-hc-build
  [[ -d $root && ! -L $root && -O $root && -f $marker && ! -L $marker &&
    -O $marker && $(<"$marker") == hc ]] || return 0

  _hc_release_pin hc "$target" "$HOME/.config/shdeps/hooks.d/hc-stack-build.lock" || return 0
  [[ $HC_PIN =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  # Offline installs and Santa can leave the previous release in place.
  # Never activate a waiting or unverified build.
  _hc_sha_matches "$binary" "$HC_BINARY_SHA" && _santa_allows "$binary" || return 0
  ds_command=$(type -P ds) || return 0
  # An offline dependency refresh can retain a ds that predates this action.
  usage=$("$ds_command" --help 2>/dev/null) || return 0
  [[ $usage == *--restart-older* ]] || return 0

  # ds owns verified live session discovery and the graceful Core handoff.
  # Run after dependency installation on every update, so a deferred upgrade
  # converges too. ds does nothing to an equal or newer running version.
  "$ds_command" --mux hc --restart-older "$binary"
)
