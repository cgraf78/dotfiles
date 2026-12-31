# shellcheck shell=bash
# Decide whether a coding agent is present on this host.
#
# Policy written for an agent that is not here clutters its config directory
# and comes back after the owner removes it. Policy missing for an agent that
# is here is worse, so the answer has three values and only a clear "absent"
# may remove anything.
#
# What identifies an agent is data in agent-rules/agents.d, so an overlay can
# add a location without this file knowing it. The agent-rules README there
# describes the row format. The content of an agent's config directory is
# deliberately not a signal: other hooks write there whether or not the agent
# is installed, so our own files would keep themselves alive.

# One entry per row: `<agent> TAB <kind> TAB <value>`, with HOME expanded. The
# manifest of the last update adds two kinds: `seen`, a place where an update
# found the agent, and `gone`, an agent that two updates in a row missed.
_DOT_AGENT_ROWS=()

# Where the last _dot_agent_presence that answered 0 found the agent.
_DOT_AGENT_FOUND=''

# Set REPLY to the agent that reads a target file, or fail when none is known.
_dot_agent_for_target() {
  local target="$1" row
  for row in "${_DOT_AGENT_ROWS[@]+"${_DOT_AGENT_ROWS[@]}"}"; do
    [[ "$row" == *$'\ttarget\t'"$target" ]] || continue
    REPLY=${row%%$'\t'*}
    return 0
  done
  return 1
}

# Load every agents.d row. Fail on anything unreadable or malformed: skipping
# one row could hide the only sign of an agent and so remove its policy.
_dot_agent_load() {
  local root="$HOME/.config/dot/merge-hooks.d/agent-rules/agents.d"
  local file agent kind value text
  _DOT_AGENT_ROWS=()

  # Without the table no target has a known agent, and callers then write all
  # of them, as they did before the table existed.
  [[ -e "$root" || -L "$root" ]] || return 0
  if [[ ! -d "$root" || ! -r "$root" || ! -x "$root" ]]; then
    dot_hook_warn "    warning: cannot read the agent table: $root"
    return 1
  fi
  for file in "$root"/*.txt; do
    # An unmatched pattern stays literal; a dangling overlay link does not
    # exist either, but its signals are missing and that must not pass.
    [[ -e "$file" || -L "$file" ]] || continue
    text=$(cat -- "$file" 2>/dev/null) || {
      dot_hook_warn "    warning: cannot read the agent table: $file"
      return 1
    }
    while read -r agent kind value; do
      [[ -n "$agent" && "$agent" != '#'* ]] || continue
      # A trailing comment or carriage return would become part of the value,
      # which would then match nothing.
      if [[ "$agent" == *[!a-z0-9-]* || -z "$value" ||
        "$value" == *[$'\t\r']* || "$value" == *' #'* ]]; then
        kind=invalid
      fi
      case "$kind" in
        command) [[ "$value" != */* ]] || kind=invalid ;;
        target | path | ignore)
          value=$(dot_expand_home "$value") && [[ "$value" == /* ]] || kind=invalid
          ;;
        *) kind=invalid ;;
      esac
      if [[ "$kind" == target ]]; then
        # Two agents sharing one file would need both answers; no agent does.
        ! _dot_agent_for_target "$value" || [[ "$REPLY" == "$agent" ]] || kind=invalid
      fi
      if [[ "$kind" == invalid ]]; then
        dot_hook_warn "    warning: invalid agent table row in $file: $agent"
        return 1
      fi
      _DOT_AGENT_ROWS+=("$agent"$'\t'"$kind"$'\t'"$value")
    done <<<"$text"
  done
  _dot_agent_load_records
}

# Add what the last update knew. Without a manifest there is nothing to add, and
# then no agent can be absent.
_dot_agent_load_records() {
  local kind agent value
  _dot_agent_rules_manifest_path && [[ -r "$REPLY" ]] || return 0
  while IFS=$'\t' read -r kind agent value; do
    case "$kind" in
      '# agent-seen') _DOT_AGENT_ROWS+=("$agent"$'\tseen\t'"$value") ;;
      '# agent-gone') _DOT_AGENT_ROWS+=("$agent"$'\tgone\t') ;;
    esac
  done <"$REPLY"
}

# A container can share the home of a host whose agents it cannot see.
#
# Args: $1 = root folder of the system; only tests give one
_dot_agent_in_container() {
  local root="${1:-}"
  [[ -e "$root/.dockerenv" || -e "$root/run/.containerenv" ]]
}

_dot_agent_path_ignored() {
  local candidate="$1" ignored
  shift
  for ignored in "$@"; do
    [[ "$candidate" == "$ignored" || "$candidate" -ef "$ignored" ]] && return 0
  done
  return 1
}

# Set REPLY to a path with its directory resolved, so that it stays valid when a
# link to that directory goes: fnm makes one for every shell.
_dot_agent_resolve() {
  local directory
  directory=$(cd -P -- "${1%/*}/" 2>/dev/null && pwd) || return 1
  REPLY="${directory%/}/${1##*/}"
}

# Succeed when nothing is at a path any more. Outside the home its directory must
# still be there: a missing one can be a volume that is not mounted, and then
# nothing is known. A directory that cannot be searched proves nothing either.
_dot_agent_path_gone() {
  local file="$1" directory="${1%/*}" home
  [[ ! -e "$file" && ! -L "$file" ]] || return 1
  while [[ -n "$directory" && ! -d "$directory" ]]; do
    directory=${directory%/*}
  done
  [[ -x "${directory:-/}" ]] || return 1
  [[ "$directory" != "${file%/*}" ]] || return 0
  home=$(cd -P -- "$HOME" 2>/dev/null && pwd) || return 1
  [[ "$directory/" == "$home"/* ]]
}

# Return 0 when the agent is present, 1 when it is absent, and 2 when this run
# cannot tell. On 2 a caller must leave things as they are: create nothing and
# remove nothing. A caller that removes on 1 should want the same answer from
# two separate runs, because an agent disappears for a moment while its package
# manager replaces it.
#
# Not finding a command proves nothing: a scheduled update or one over plain ssh
# can have a shorter PATH than a terminal. So absent means that earlier updates
# found the agent, and that it is gone from every place where they did.
#
# Call _dot_agent_load first. An agent without a command or path row is 2.
_dot_agent_presence() {
  local agent="$1" row kind value directory candidate search
  local signals=0 unsure=0 gone=0 proof=0
  local -a names=() patterns=() ignored=() directories=() seen=()
  _DOT_AGENT_FOUND=''

  for row in "${_DOT_AGENT_ROWS[@]+"${_DOT_AGENT_ROWS[@]}"}"; do
    [[ "$row" == "$agent"$'\t'* ]] || continue
    row=${row#*$'\t'}
    kind=${row%%$'\t'*}
    value=${row#*$'\t'}
    case "$kind" in
      command) names+=("$value") signals=1 ;;
      path) patterns+=("$value") signals=1 ;;
      ignore) ignored+=("$value") ;;
      seen) seen+=("$value") ;;
      gone) gone=1 ;;
    esac
  done
  ((signals)) || return 2

  # Walk PATH here rather than use `command -v`, which stops at the first
  # match: an ignored wrapper may stand in front of the real program.
  search="$PATH:"
  while [[ -n "$search" ]]; do
    directory=${search%%:*}
    search=${search#*:}
    [[ "$directory" == /* && -d "$directory" ]] && directories+=("$directory")
  done
  for directory in "${directories[@]+"${directories[@]}"}"; do
    [[ -x "$directory" ]] || unsure=1
    for value in "${names[@]+"${names[@]}"}"; do
      candidate="$directory/$value"
      [[ -f "$candidate" && -x "$candidate" ]] || continue
      _dot_agent_path_ignored "$candidate" "${ignored[@]+"${ignored[@]}"}" && continue
      _DOT_AGENT_FOUND="$candidate"
      return 0
    done
  done

  # Rows may hold glob patterns, for example for a versioned directory. An
  # empty IFS keeps a home directory with spaces in one word.
  local IFS=
  for value in "${patterns[@]+"${patterns[@]}"}"; do
    # shellcheck disable=SC2086 # pattern expansion is the point
    for candidate in $value; do
      [[ -e "$candidate" ]] || continue
      _dot_agent_path_ignored "$candidate" "${ignored[@]+"${ignored[@]}"}" && continue
      _DOT_AGENT_FOUND="$candidate"
      return 0
    done
  done

  for value in "${seen[@]+"${seen[@]}"}"; do
    _dot_agent_path_ignored "$value" "${ignored[@]+"${ignored[@]}"}" && continue
    if [[ -e "$value" ]]; then
      _DOT_AGENT_FOUND="$value"
      return 0
    fi
    _dot_agent_path_gone "$value" || unsure=1
    proof=1
  done
  # An agent that is gone already needs no more proof.
  ((proof || gone)) || unsure=1

  _dot_agent_in_container && unsure=1
  ((unsure == 0)) || return 2
  return 1
}

# The manifest is generated state rather than user configuration: its records
# contain resolved overlay paths which can differ across machines and runs.
_dot_agent_rules_manifest_path() {
  dot_xdg_path state "dot/agent-rules-sync-manifest-v1.tsv"
}

# Succeed only when an agent is absent now and was absent on two updates in a
# row, so that another hook may remove what it wrote for that agent. The
# agent-rules hook counts the misses in its manifest. Hooks run in parallel, and
# this one may read the manifest of this update or of the last; both are right,
# because only a second miss writes the marker.
#
# Call _dot_agent_load first.
_dot_agent_gone() {
  local agent="$1" answer=0 manifest
  _dot_agent_presence "$agent" || answer=$?
  ((answer == 1)) || return 1
  _dot_agent_rules_manifest_path || return 1
  manifest="$REPLY"
  [[ -r "$manifest" ]] && grep -Fxq -- $'# agent-gone\t'"$agent" "$manifest"
}
