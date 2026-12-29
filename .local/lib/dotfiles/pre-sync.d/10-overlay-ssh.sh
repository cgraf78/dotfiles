# shellcheck shell=bash
# Prepare client-owned SSH host aliases before dot may clone private overlays.
# The standalone engine owns only this generic pre-sync lifecycle; all SSH
# syntax, identity-file policy, and managed markers remain in dotfiles.
dot_hook_source merge-hooks.d/lib/managed-block.sh || return

# Succeed when FILE already holds every BLOCK as it is, no host of the user below
# an alias and, for the reconcile stage, no other alias block. A merge moves its
# blocks to the end of the file. The ssh merge hook does the same with its own,
# so without this check the two would swap places, and rewrite the file, on every
# update. SSH takes the first match, so a host the user adds at the end must
# still move above the aliases to override one.
_overlay_ssh_current() {
  local file=$1 stage=$2 text block count
  shift 2

  [[ -f $file ]] || return 1
  text=$'\n'$(<"$file")$'\n'
  for block in "$@"; do
    [[ $text == *$'\n'"$block"$'\n'* ]] || return 1
  done
  count=$(awk '
    index($0, "# dot-managed:") == 1 && / begin$/ {
      managed = 1
      if (index($0, "# dot-managed:overlay-ssh:") == 1) aliases++
      next
    }
    managed { if (index($0, "# dot-managed:") == 1 && / end$/) managed = 0; next }
    aliases && /[^ \t\r]/ { below = 1; exit }
    END { if (below) exit 1; print aliases + 0 }
  ' "$file") || return 1
  [[ $stage == prepare ]] || ((count == $#))
}

prepare() {
  local stage=${DOT_PRE_SYNC_STAGE-}
  local destination entry name path url descriptor optional sync extra
  local companion origin body target_host proxy_cmd block
  local -a blocks=()

  case $stage in
    prepare | reconcile) ;;
    *)
      dot_hook_warn "invalid overlay SSH stage: $stage"
      return 1
      ;;
  esac

  destination=$HOME/.ssh/config
  # Failing here would stop the repository stage, and with it every later fix.
  # Keep the old aliases; the ssh merge hook fails on the same damage.
  _dot_managed_blocks_complete "$destination" '# dot-managed:overlay-ssh:' ||
    return 0

  # Standalone Dot passes only selected, descriptor-valid, host/platform-
  # eligible records through its one-use worker context. Derive companions
  # from those records instead of rediscovering every configured overlay.
  for entry in "${OVERLAYS[@]+"${OVERLAYS[@]}"}"; do
    # shellcheck disable=SC2034 # Decode and validate the complete context record.
    IFS='|' read -r name path url descriptor optional sync extra <<<"$entry"
    [[ -z $extra && -n $name && -n $descriptor && -n $sync ]] || return 1
    [[ $sync == git ]] || continue
    companion=${descriptor%.conf}.ssh
    [[ -e $companion || -L $companion ]] || continue
    [[ -f $companion && ! -L $companion && -r $companion ]] || return 1
    grep -qm1 '^Host ' "$companion" || continue
    origin=$(realpath "$companion") || return 1
    body=$(<"$companion")
    body=${body%$'\n'}

    if [[ $body != *ProxyCommand* ]]; then
      # Read the file itself. This awk stops at its match, and the worker runs
      # with `pipefail`: a `printf` that still had a line to write would die of
      # SIGPIPE and end the hook, now and then, before it wrote anything.
      target_host=$(awk '/^[[:space:]]+HostName / { print $2; exit }' \
        <"$companion")
      if [[ -n $target_host && -f $destination && ! -L $destination ]]; then
        proxy_cmd=$(awk -v host="$target_host" '
          /^(Host|Match) / { active=($1 == "Host" && $2 == host) }
          active && /^[[:space:]]+ProxyCommand / {
            sub(/^[[:space:]]+/, "  ")
            print
            exit
          }
        ' "$destination")
        [[ -z $proxy_cmd ]] || body=$body$'\n'$proxy_cmd
      fi
    fi

    block=$(dot_managed_block_build \
      "# dot-managed:overlay-ssh:$name" "$origin" "$body") || return
    blocks+=("$block")
  done

  [[ ${#blocks[@]} -gt 0 || -f $destination ]] || return 0
  _overlay_ssh_current "$destination" "$stage" "${blocks[@]}" && return 0
  if [[ $stage == prepare ]]; then
    # Phase one does not yet know the final profile, so it may refresh only the
    # supplied blocks and must preserve other members of the managed family. The
    # single-block merge would find a marker anywhere in a line, so a comment that
    # quotes one would take the hosts below it along. The family merge needs an
    # exact line, and with the blank behind the name it finds that block alone.
    for block in "${blocks[@]}"; do
      name=${block%%$'\n'*}
      dot_managed_block_merge_family "$destination" "${name%begin}" "$block" || return
    done
  else
    dot_managed_block_merge_family \
      "$destination" '# dot-managed:overlay-ssh:' "${blocks[@]}"
  fi
}
