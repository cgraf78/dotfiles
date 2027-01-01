# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source merge-hooks.d/lib/agent-rules-budget.sh || return
dot_hook_source merge-hooks.d/lib/agent-presence.sh || return

# shellcheck shell=bash
# Resolve dotfiles-owned rule policy for the standalone agent-rules-sync provider.
#
# Dotfiles deliberately retains source ordering, overlay trust, and target
# selection. The provider owns all generic parsing, rendering, publication,
# migration, and cleanup behavior. Keeping this hook at that boundary prevents
# the reusable repository from learning anything about dot overlay internals.

# Expand the intentionally small target-file policy language without sourcing
# configuration as shell. Symbolic provider targets can be added later if they
# create real value; preserving the existing declarative files is simpler now.
_dot_agent_rules_expand_target() {
  local target="$1"
  local home_ref="\$HOME"
  local tilde_ref="~"
  case "$target" in
    "$home_ref") printf '%s\n' "$HOME" ;;
    "$home_ref"/*) printf '%s/%s\n' "$HOME" "${target#"$home_ref"/}" ;;
    "$tilde_ref") printf '%s\n' "$HOME" ;;
    "$tilde_ref"/*) printf '%s/%s\n' "$HOME" "${target#"$tilde_ref"/}" ;;
    /*) printf '%s\n' "$target" ;;
    *)
      dot_hook_warn "    warning: agent rule target is not an absolute path: $target"
      return 1
      ;;
  esac
}

_dot_agent_rules_sources() {
  _dot_family_sources_resolve "$HOME/.config/agent-rules/rules.d" md || return 1
  # The prose has a first-class config home; only target-profile selection
  # remains merge-hook config. The generic family helper still provides the
  # established numeric ordering and .replace semantics at this new root.
  dot_family_files_matching \
    "$HOME/.config/agent-rules/rules.d" \
    '[0-9][0-9][0-9]-*.md' \
    '[0-9][0-9][0-9]-*.replace/*.md'
}

_dot_agent_rules_target_confs() {
  _dot_family_sources_resolve \
    "$HOME/.config/dot/merge-hooks.d/agent-rules/targets.d" txt conf || return 1
  dot_hook_family_files_matching \
    agent-rules/targets.d \
    '*.txt' '*.replace/*.txt' \
    '*.conf' '*.replace/*.conf'
}

# TSV is intentionally used so manifests stay inspectable and shell tooling
# can produce them without a serializer. Reject its delimiters before writing
# anything so a path can never silently become a different policy record.
_dot_agent_rules_manifest_field_valid() {
  local field="$1"
  [[ -n "$field" &&
    "$field" != *$'\t'* &&
    "$field" != *$'\n'* &&
    "$field" != *$'\r'* ]]
}

# A folder that is gone or cannot be read gives an empty listing, and a target
# without rules is a target whose rules the provider removes.
_dot_agent_rules_emit_rules() {
  local listing source
  listing=$(_dot_agent_rules_sources) || return 1
  if [[ -z "$listing" ]]; then
    dot_hook_warn "    warning: no agent rule is found in ~/.config/agent-rules/rules.d"
    return 1
  fi
  while IFS= read -r source; do
    [[ -n "$source" ]] || continue
    _dot_agent_rules_manifest_field_valid "$source" || return 1
    printf 'rule\t%s\n' "$source" || return 1
  done <<<"$listing"
}

_dot_agent_rules_emit_playbooks() {
  local root="$1" listing file route

  # An absent playbook root represents an empty optional input. Once the root
  # exists, discovery errors are fatal because silently dropping an overlay's
  # policy would publish an incomplete ruleset.
  [[ -d "$root" ]] || return 0
  listing=$(_dot_playbook_files) || return 1
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    case "$file" in
      "$root"/*.md) route=${file#"$root"/} ;;
      *) return 1 ;;
    esac
    _dot_agent_rules_manifest_field_valid "$route" || return 1
    _dot_agent_rules_manifest_field_valid "$file" || return 1
    printf 'playbook\t%s\t%s\n' "$route" "$file" || return 1
  done <<<"$listing"
}

# Agent id -> present, missing (first miss), gone, or unsure.
declare -gA _DOT_AGENT_RULES_STATE=()

# Report whether there is something to keep: the file exists and the last
# update selected it. A file the owner deleted must not come back while its
# agent is absent. An unreadable manifest counts as a selection, so losing it
# cannot remove a file.
_dot_agent_rules_was_written() {
  local target="$1" installed="$2" status=0
  [[ -e "$target" ]] || return 1
  [[ -r "$installed" ]] || return 0
  # Only 1 means that the line is not there. Any other failure is no answer.
  grep -Fxq -- $'target-file\t'"$target" "$installed" || status=$?
  ((status != 1))
}

# Record where an agent was found, now and in earlier updates. Only these places
# can later prove that it is gone, so they stay until something else shows that
# the agent is here and they are really gone. A container cannot tell that about
# the places of the host whose home it shares.
#
# Args: $1 = agent, $2 = its presence, right after _dot_agent_presence
_dot_agent_rules_emit_seen() {
  local agent="$1" answer="$2" row location found=''
  if ((answer == 0)) && _dot_agent_resolve "$_DOT_AGENT_FOUND" &&
    _dot_agent_rules_manifest_field_valid "$REPLY"; then
    found="$REPLY"
    printf '# agent-seen\t%s\t%s\n' "$agent" "$found" || return 1
  fi
  for row in "${_DOT_AGENT_ROWS[@]+"${_DOT_AGENT_ROWS[@]}"}"; do
    [[ "$row" == "$agent"$'\tseen\t'* ]] || continue
    location=${row#*$'\tseen\t'}
    [[ "$location" != "$found" ]] || continue
    ((answer != 0)) || _dot_agent_in_container ||
      ! _dot_agent_path_gone "$location" || continue
    printf '# agent-seen\t%s\t%s\n' "$agent" "$location" || return 1
  done
  return 0
}

# Emit a marker for every agent in the table that is absent, and set
# _DOT_AGENT_RULES_STATE for the target decisions below. An agent is gone only
# when two updates in a row miss it: a package manager removes a program for a
# moment while it replaces it. An unsure run keeps the marker as it was, and a
# check only reports what an update would still accept, so neither counts as a
# miss. The provider skips the markers as comments; `_dot_agent_gone` reads them.
#
# Args: $1 = installed manifest, $2 = update or check
_dot_agent_rules_emit_agents() {
  local installed="$1" mode="$2" row agent answer marker old
  _DOT_AGENT_RULES_STATE=()

  for row in "${_DOT_AGENT_ROWS[@]+"${_DOT_AGENT_ROWS[@]}"}"; do
    agent=${row%%$'\t'*}
    [[ -z "${_DOT_AGENT_RULES_STATE[$agent]+x}" ]] || continue
    old=''
    for marker in agent-missing agent-gone; do
      if [[ -r "$installed" ]] && grep -Fxq -- "# $marker"$'\t'"$agent" "$installed"; then
        old="$marker"
      fi
    done
    answer=0
    _dot_agent_presence "$agent" || answer=$?
    _dot_agent_rules_emit_seen "$agent" "$answer" || return 1
    case "$answer" in
      0) marker='' ;;
      1)
        marker="${old:-agent-missing}"
        [[ -z "$old" || "$mode" != update ]] || marker="agent-gone"
        ;;
      *) marker="$old" ;;
    esac
    [[ -z "$marker" ]] || printf '# %s\t%s\n' "$marker" "$agent" || return 1
    case "$answer" in
      0) _DOT_AGENT_RULES_STATE[$agent]=present ;;
      1) _DOT_AGENT_RULES_STATE[$agent]="${marker#agent-}" ;;
      *) _DOT_AGENT_RULES_STATE[$agent]=unsure ;;
    esac
  done
}

# Decide whether a target belongs in the manifest. A target whose agent is not
# in the agent table is unconditional. Unless the agent is present or gone, the
# target stays as the last update left it.
_dot_agent_rules_target_wanted() {
  local target="$1" installed="$2" agent
  _dot_agent_for_target "$target" || return 0
  agent="$REPLY"
  [[ "${_DOT_AGENT_RULES_STATE[$agent]}" != present ]] || return 0
  _dot_agent_rules_was_written "$target" "$installed" || return 1
  [[ "${_DOT_AGENT_RULES_STATE[$agent]}" == gone ]] || return 0
  _DOT_AGENT_RULES_DROPPED+=("$agent"$'\t'"$target")
  return 1
}

# The provider removes the rules from every target that the manifest no longer
# names. So a line that cannot be read, or a list without any target, fails
# rather than taking the rules away from an agent.
_dot_agent_rules_emit_targets() {
  local installed="$1" mode="$2" listing conf line target
  local -A seen=()

  _DOT_AGENT_RULES_DROPPED=()
  _dot_agent_load || return 1
  _dot_agent_rules_emit_agents "$installed" "$mode" || return 1
  listing=$(_dot_agent_rules_target_confs) || return 1
  while IFS= read -r conf; do
    [[ -n "$conf" ]] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
      line=$(printf '%s\n' "$line" |
        sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//') || return 1
      [[ -n "$line" ]] || continue
      target=$(_dot_agent_rules_expand_target "$line") || return 1
      _dot_agent_rules_manifest_field_valid "$target" || return 1
      [[ -n "${seen[$target]+x}" ]] && continue
      seen[$target]=1
      _dot_agent_rules_target_wanted "$target" "$installed" || continue
      printf 'target-file\t%s\n' "$target" || return 1
    done <"$conf" || return 1
  done <<<"$listing"
  if ((${#seen[@]} == 0)); then
    dot_hook_warn "    warning: no agent rule target is listed"
    return 1
  fi
}

# Every line that is written is checked, here and in the functions above. The
# provider takes a line that is not there as a decision and removes those rules,
# so a manifest cut by a full disk must never replace the last one.
#
# Args: $1 = destination, $2 = installed manifest, $3 = update or check
_dot_agent_rules_build_manifest() {
  local destination="$1" installed="$2" mode="$3" rule_root playbook_root

  rule_root="$HOME/.config/agent-rules/rules.d"
  playbook_root=$(_dot_playbook_root) || return 1
  _dot_agent_rules_manifest_field_valid "$destination" || return 1
  _dot_agent_rules_manifest_field_valid "$rule_root" || return 1
  _dot_agent_rules_manifest_field_valid "$playbook_root" || return 1

  {
    printf 'version\tagent-rules-sync-manifest-v1\n' &&
      printf 'rule-root\t%s\n' "$rule_root" &&
      printf 'playbook-root\t%s\n' "$playbook_root" &&
      _dot_agent_rules_emit_rules &&
      _dot_agent_rules_emit_playbooks "$playbook_root" &&
      _dot_agent_rules_emit_targets "$installed" "$mode"
  } >"$destination"
}

# Build the complete manifest beside its destination and rename it only after
# every dot-owned trust and policy input has resolved. This keeps the previous
# good manifest intact if an overlay link is stale or a path cannot be encoded.
_dot_agent_rules_write_manifest() {
  local manifest tmp

  _dot_agent_rules_manifest_path || return 1
  manifest="$REPLY"
  # mkdir honors the caller's existing state directory, while a newly created
  # directory is private even under an unexpectedly permissive umask.
  (umask 077 && mkdir -p "$(dirname "$manifest")") || return 1
  dot_sibling_tmp_for "$manifest" || return 1
  tmp="$REPLY"

  _dot_agent_rules_build_manifest "$tmp" "$manifest" update || {
    rm -f "$tmp"
    return 1
  }
  chmod 600 "$tmp" || {
    rm -f "$tmp"
    return 1
  }
  mv "$tmp" "$manifest" || {
    rm -f "$tmp"
    return 1
  }
  REPLY="$manifest"
}

# List the targets the installed manifest records, one per line, so doctor
# measures exactly the files the last update rendered.
_dot_agent_rules_installed_targets() {
  local manifest kind target

  _dot_agent_rules_manifest_path || return 1
  manifest="$REPLY"
  [[ -r "$manifest" ]] || return 1
  while IFS=$'\t' read -r kind target _ || [[ -n "$kind" ]]; do
    [[ "$kind" == target-file && -n "$target" ]] || continue
    printf '%s\n' "$target"
  done <"$manifest"
}

# List only playbooks selected in the installed manifest, whose sources may
# be overlay-owned links. Do not scan the config directory for local files.
_dot_agent_rules_installed_playbooks() {
  local manifest kind route source

  _dot_agent_rules_manifest_path || return 1
  manifest="$REPLY"
  [[ -r "$manifest" ]] || return 1
  while IFS=$'\t' read -r kind route source || [[ -n "$kind" ]]; do
    [[ "$kind" == playbook && -n "$route" && -n "$source" ]] || continue
    printf '%s\n' "$source"
  done <"$manifest"
}

# Report whether the installed manifest and targets match current policy for
# dot doctor. Dotfiles owns only the manifest: rebuilding it catches source,
# overlay, and target-profile changes since the last update. Whether each
# target is current is the provider's `check` contract, so this adapter never
# learns its ownership markers, header lines, or target mode.
#
# REPLY is a reason key, optionally followed by TAB and a detail. A provider
# target state arrives as `target-<state>` so doctor can name the file.
_dot_agent_rules_check_installed() {
  local provider manifest mode work status state target line=''

  REPLY='provider-missing'
  provider=$(command -v agent-rules-sync) || return 1
  REPLY='manifest-path-failed'
  _dot_agent_rules_manifest_path || return 1
  manifest="$REPLY"
  REPLY='manifest-missing'
  [[ -f "$manifest" ]] || return 1
  # The manifest names private source paths and is written 0600 by
  # _dot_agent_rules_write_manifest above; this checks dotfiles' own policy.
  mode=$(stat -c '%a' "$manifest" 2>/dev/null || stat -f '%Lp' "$manifest" 2>/dev/null) || {
    REPLY='manifest-mode-unreadable'
    return 1
  }
  if [[ "$mode" != 600 ]]; then
    REPLY='manifest-mode'
    return 1
  fi
  REPLY='temporary-workspace-failed'
  work=$(mktemp -d 2>/dev/null || mktemp -d -t dot-agent-rules-check) || return 1

  # The markers for absent agents are bookkeeping between updates, not policy.
  if ! _dot_agent_rules_build_manifest "$work/expected.tsv" "$manifest" check; then
    REPLY='source-selection-failed'
  elif ! sed '/^# agent-/d' "$work/expected.tsv" >"$work/expected.policy" ||
    ! sed '/^# agent-/d' "$manifest" >"$work/installed.policy" ||
    ! dot_config_files_equal "$work/expected.policy" "$work/installed.policy"; then
    REPLY='manifest-mismatch'
  else
    "$provider" check --manifest "$manifest" >"$work/check.out" 2>"$work/check.err"
    status=$?
    case "$status" in
      0) REPLY='current' ;;
      2)
        # Our invocation is fixed and valid, so a usage status means a
        # provider release from before `check`, which rejects the unknown
        # command without touching anything. Hosts float to the latest
        # provider, so this is a rollout window, not a policy failure.
        # Bash also exits 2 on a syntax error, so confirm the launcher
        # itself still works before calling it merely old.
        if "$provider" --help >/dev/null 2>&1; then
          REPLY='provider-check-unsupported'
        else
          REPLY='check-failed'
        fi
        ;;
      3)
        # Any state other than `current` is drift, including states a newer
        # provider adds later; report the first so doctor can name a file.
        REPLY='check-failed'
        while IFS=$'\t' read -r state target || [[ -n "$state" ]]; do
          [[ -n "$state" && "$state" != current ]] || continue
          REPLY="target-$state"$'\t'"$target"
          break
        done <"$work/check.out"
        ;;
      *)
        # Carry the provider's own first error line so doctor can show why
        # validation failed without rerunning anything.
        REPLY='check-failed'
        IFS= read -r line <"$work/check.err" || :
        [[ -z "$line" ]] || REPLY+=$'\t'"$line"
        ;;
    esac
  fi

  rm -rf "$work"
  [[ "$REPLY" == current ]]
}

merge() {
  _dot_tool_present agent-rules || return 0
  local provider manifest dropped
  provider=$(command -v agent-rules-sync) || return 0

  _dot_agent_rules_write_manifest || {
    dot_hook_warn "    warning: invalid agent rule policy; keeping existing generated rules"
    return 2
  }
  manifest="$REPLY"

  dot_hook_log "  Agent rules"
  for dropped in "${_DOT_AGENT_RULES_DROPPED[@]+"${_DOT_AGENT_RULES_DROPPED[@]}"}"; do
    dot_hook_log "    ${dropped%%$'\t'*} is not installed; removing its rules: ${dropped#*$'\t'}"
  done
  "$provider" --manifest "$manifest"
}
