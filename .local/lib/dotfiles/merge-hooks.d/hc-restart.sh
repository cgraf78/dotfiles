# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source herdr.sh || return

merge() (
  [[ ${DOTFILES_KEEP_SESSIONS:-0} != 1 ]] || return 0
  _herdr_target || return 0
  local target=$REPLY binary public helper version channel digest
  public=$(type -P hc) || return 0
  binary=$(readlink "$public") || return 0
  # Only the installer-owned payload may replace a live server. In particular,
  # a bundled desktop Core and a separately installed hc are ineligible.
  [[ $binary == /*/herdrdev/herdr-core/herdr-core && -f $binary &&
    ! -L $binary && -O $binary && -x $binary ]] || return 0
  # Use the receipt for the exact installed bytes. A failed or deferred
  # download cannot activate a staging executable.
  _hc_verified hc "$binary" && _santa_allows "$binary" || return 0
  version=$REPLY
  digest=$HC_VERIFIED_SHA
  _hc_core_channel "$target" || return 0
  channel=$REPLY
  # If a channel change was deferred or unavailable, the old verified
  # executable can remain installed. Do not activate that opposite channel.
  _hc_core_version_channel "$version" && [[ $REPLY == "$channel" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  dot_hook_file hc-sessions.py || return 1
  helper=$REPLY

  # Shdeps and this hook apply the same release policy; the private helper
  # authenticates and restarts exact live session identities through HC's
  # native protocol. Run after every dependency refresh so a deferred
  # activation converges even if the binary is current.
  local inventory rows name core_id current current_channel failed=0
  inventory=$(python3 -I -S "$helper" list-managed "$binary") || failed=1
  # Reject malformed inventories before acting. Read individual raw fields,
  # preserving spaces in session names; no control characters can split them.
  rows=$(jq -rs '
    def token: type == "string" and length > 0 and (test("[[:cntrl:]]") | not);
    if length == 1 and (.[0] | type == "array" and all(.[]; type == "object" and
        ([.name, .core_id, .version] | all(.[]; token)))) then
      .[0][] | .name, .core_id, .version
    else error("invalid managed Core inventory")
    end
  ' <<<"$inventory") || return 1
  [[ -n $rows ]] || return "$failed"
  while IFS= read -r name && IFS= read -r core_id && IFS= read -r current; do
    [[ $current != "$version" ]] || continue
    _hc_core_version_channel "$current" || continue
    current_channel=$REPLY
    if ! _hc_core_not_older "$version" "$current"; then
      # A newer running core in the same channel is already satisfactory.
      # A requested publisher switch must never downgrade its version.
      if [[ $current_channel != "$channel" ]]; then
        dot_hook_warn "  Core: cannot switch session $name from $current to $version: release would decrease"
        failed=1
      fi
      continue
    fi
    python3 -I -S "$helper" restart-session "$binary" "$name" "$core_id" "$current" "$version" "$digest" || failed=1
  done <<<"$rows"
  return "$failed"
)
