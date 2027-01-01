# shellcheck shell=bash
# dot doctor: Installed agent-rule policy checks.

_dr_agent_rules_installed_status() {
  local hook=${DOT_AGENT_RULES_HOOK:-$DOT_EXTENSIONS_DIR/merge-hooks.d/agent-rules.sh}

  [[ -r "$hook" ]] || return 1
  (
    # Reuse the merge hook's source-selection and provider boundary so doctor
    # cannot silently drift into a second policy renderer. A Dot without the
    # public hook runtime cannot answer at all; say so with its own status.
    _dr_hook_runtime_source || exit 3
    # shellcheck source=/dev/null
    . "$hook" || exit 1
    _dot_agent_rules_check_installed
    status=$?
    printf '%s\n' "$REPLY"
    exit "$status"
  )
}

# Warn once a live target passes this share of the shared byte budget, so
# the next rule lands as a deliberate trim instead of a failed rule test.
_DR_AGENT_RULES_BUDGET_WARN_PERCENT=95

# Print the relevant budget(s), then each installed source or target, one per
# line. Like the currency check, use the merge hook's manifest inventory.
_dr_agent_rules_budget_inputs() {
  local hook=${DOT_AGENT_RULES_HOOK:-$DOT_EXTENSIONS_DIR/merge-hooks.d/agent-rules.sh}
  local kind=${1:-target} byte_limit

  [[ -r "$hook" ]] || return 1
  (
    _dr_hook_runtime_source || exit 1
    # shellcheck source=/dev/null
    . "$hook" || exit 1
    # An older hook may lack these helpers; skip the unavailable measurement.
    case "$kind" in
      target)
        declare -F _dot_agent_rules_budget_bytes >/dev/null || exit 1
        declare -F _dot_agent_rules_installed_targets >/dev/null || exit 1
        _dot_agent_rules_budget_bytes
        printf '%s\n' "$REPLY"
        _dot_agent_rules_installed_targets
        ;;
      playbook)
        declare -F _dot_agent_rules_playbook_warn_bytes >/dev/null || exit 1
        declare -F _dot_agent_rules_playbook_warn_lines >/dev/null || exit 1
        declare -F _dot_agent_rules_installed_playbooks >/dev/null || exit 1
        _dot_agent_rules_playbook_warn_bytes
        byte_limit=$REPLY
        _dot_agent_rules_playbook_warn_lines
        printf '%s\t%s\n' "$byte_limit" "$REPLY"
        _dot_agent_rules_installed_playbooks
        ;;
      *) exit 1 ;;
    esac
  )
}

# Playbooks are loaded individually on demand. Warn about large reads without
# making publication fail or imposing a mandatory split on a coherent topic.
# Only measure a current, provider-validated manifest, not arbitrary paths.
_dr_check_agent_playbook_sizes() {
  local inputs byte_limit line_limit playbook counts bytes lines reason
  local -a large=()

  inputs=$(_dr_agent_rules_budget_inputs playbook) || return 0
  {
    IFS=$'\t' read -r byte_limit line_limit || return 0
    [[ $byte_limit =~ ^[1-9][0-9]*$ && $line_limit =~ ^[1-9][0-9]*$ ]] || return 0
    while IFS= read -r playbook; do
      [[ -n "$playbook" && -f "$playbook" && -r "$playbook" ]] || continue
      counts=$(wc -lc <"$playbook") || continue
      IFS=$' \t' read -r lines bytes <<<"$counts"
      [[ $bytes =~ ^[0-9]+$ && $lines =~ ^[0-9]+$ ]] || continue
      ((bytes > byte_limit || lines >= line_limit)) || continue
      # wc counts newlines. Count logical lines for candidates near the limit
      # or already over the byte limit, including an unterminated last line.
      lines=$(awk 'END { print NR }' "$playbook") || continue
      [[ $lines =~ ^[0-9]+$ ]] || continue
      if ((bytes > byte_limit && lines > line_limit)); then
        reason='byte and line limits exceeded'
      elif ((bytes > byte_limit)); then
        reason='byte limit exceeded'
      elif ((lines > line_limit)); then
        reason='line limit exceeded'
      else
        continue
      fi
      large+=("$(_dr_tilde "$playbook"): $bytes / $byte_limit bytes, $lines / $line_limit lines ($reason)")
    done
  } <<<"$inputs"

  if ((${#large[@]} > 0)); then
    _dr_list_row warn 'playbook size exceeds advisory read limits' \
      'Review the affected playbooks for scope and complete single-file reads. Split only when the procedure or observed delivery warrants it.' \
      "${large[@]}"
  fi
}

# Measure each live target against the budget. The whole file counts because
# that is what the agent loads, including any text outside the managed block.
# A target that is missing or unreadable is the currency check's to report,
# so it is skipped here, and so is a doctor that cannot read the inputs.
_dr_check_agent_rules_budget() {
  local inputs budget limit target size largest=0 over=0
  local -a near=()

  inputs=$(_dr_agent_rules_budget_inputs) || return 0
  {
    IFS= read -r budget || return 0
    [[ $budget =~ ^[1-9][0-9]*$ ]] || return 0
    limit=$((budget * _DR_AGENT_RULES_BUDGET_WARN_PERCENT / 100))
    while IFS= read -r target; do
      [[ -n "$target" && -f "$target" && -r "$target" ]] || continue
      size=$(wc -c <"$target") || continue
      size=${size//[[:space:]]/}
      [[ $size =~ ^[0-9]+$ ]] || continue
      ((size <= largest)) || largest=$size
      ((size <= budget)) || over=1
      ((size > limit)) || continue
      if ((size > budget)); then
        near+=("$(_dr_tilde "$target"): $size / $budget bytes, $((size - budget)) over")
      else
        near+=("$(_dr_tilde "$target"): $size / $budget bytes")
      fi
    done
  } <<<"$inputs"

  if ((${#near[@]} == 0)); then
    ((largest > 0)) || return 0
    _dr_ok "generated policy is within its size budget" "largest: $largest / $budget bytes"
  elif ((over)); then
    _dr_list_row warn "generated policy exceeds its $budget-byte budget" \
      "tighten the always-loaded rules.d fragments (base or overlay), move task-specific detail to a playbook, or trim text outside the generated block in a listed file, then run 'dot update -f'" \
      "${near[@]}"
  else
    _dr_list_row warn "generated policy is near its $budget-byte budget (over $_DR_AGENT_RULES_BUDGET_WARN_PERCENT%)" \
      "tighten the always-loaded rules.d fragments (base or overlay), or trim text outside the generated block in a listed file, before adding more rules" \
      "${near[@]}"
  fi
}

_dr_check_agent_rules() {
  local account_home

  _dr_section "Agent rules"

  if [[ "${DOT_TEST:-0}" == 1 && "${DOT_TEST_AGENT_RULES_CHECK:-0}" != 1 ]]; then
    _dr_skip "generated policy check skipped in isolated tests"
  elif [[ "${DOT_TEST_AGENT_RULES_CHECK:-0}" != 1 ]] && ! _dr_account_home; then
    _dr_skip "generated policy check skipped: account home could not be resolved"
  elif [[ "${DOT_TEST_AGENT_RULES_CHECK:-0}" != 1 ]]; then
    account_home="$REPLY"
    if [[ ! -d "$HOME" || ! "$HOME" -ef "$account_home" ]]; then
      _dr_skip "generated policy check skipped: HOME is not the account home: $HOME"
      return 0
    fi
    _dr_check_agent_rules_installed
  else
    _dr_check_agent_rules_installed
  fi
}

_dr_check_agent_rules_installed() {
  if ! command -v agent-rules-sync >/dev/null 2>&1; then
    _dr_skip "generated policy check skipped: agent-rules-sync not found"
  else
    local result reason detail status
    if result=$(_dr_agent_rules_installed_status); then
      status=0
    else
      status=$?
    fi
    IFS=$'\t' read -r reason detail <<<"$result"
    if [[ "$status" -eq 0 ]]; then
      _dr_ok "generated policy is current"
      _dr_check_agent_playbook_sizes
    elif [[ "$status" -eq 3 && -z "$reason" ]]; then
      _dr_skip "generated policy check skipped" \
        "this dot has no public hook runtime; run 'dot update' to upgrade it"
    else
      case "$reason" in
        provider-check-unsupported)
          # A provider from before `check` cannot answer; that is a rollout
          # gap the next update closes, not evidence of drift.
          _dr_hint_row skip "generated policy check skipped: agent-rules-sync has no 'check' command" "" \
            "run 'dot update -f' to upgrade agent-rules-sync, then rerun 'dot doctor'"
          ;;
        manifest-missing)
          _dr_hint_row fail "generated policy manifest is missing" "" "run 'dot update -f'"
          ;;
        manifest-mismatch)
          _dr_hint_row fail "generated policy manifest is stale" "" "run 'dot update -f'"
          ;;
        manifest-mode | target-mode)
          _dr_hint_row fail "generated policy permissions are unsafe${detail:+: $detail}" "" \
            "run 'dot update -f'"
          ;;
        target-missing)
          _dr_hint_row fail "generated policy target is missing: $detail" "" "run 'dot update -f'"
          ;;
        target-stale)
          _dr_hint_row fail "generated policy target was modified: $detail" "" "run 'dot update -f'"
          ;;
        target-unmanaged)
          _dr_hint_row fail "generated policy target has no managed block: $detail" "" "run 'dot update -f'"
          ;;
        target-malformed)
          _dr_hint_row fail "generated policy target has a malformed managed block: $detail" "" \
            "fix or remove the unbalanced agent-rules-sync markers, then run 'dot update -f'"
          ;;
        target-not-file)
          _dr_hint_row fail "generated policy target is not a regular file: $detail" "" \
            "move it aside, then run 'dot update -f'"
          ;;
        target-*)
          # A newer provider may report states this check predates; any
          # non-current state is still drift that a sync repairs.
          _dr_hint_row fail "generated policy target is not current (${reason#target-}): $detail" "" \
            "run 'dot update -f'"
          ;;
        source-selection-failed)
          _dr_hint_row fail "agent rule source selection failed" "" \
            "check ~/.config/dot/merge-hooks.d/agent-rules and the overlay trust inputs, then run 'dot update -f'"
          ;;
        check-failed)
          _dr_hint_row fail "agent rule validation failed" "$detail" \
            "run 'dot update -f' to see the agent-rules-sync error"
          ;;
        '')
          # Nothing came back: the hook runtime or the hook did not load.
          _dr_hint_row fail "agent rule validation could not run" \
            "the agent-rules merge hook did not load" "run 'dot update -f', then rerun 'dot doctor'"
          ;;
        *)
          _dr_hint_row fail "agent rule validation failed: $reason" "" \
            "run 'dot update -f' to regenerate, and report the reason if it persists"
          ;;
      esac
    fi
    _dr_check_agent_rules_budget
  fi
}
