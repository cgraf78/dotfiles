# shellcheck shell=bash
# Byte budget for one rendered agent-rules target.
#
# Every agent session loads the whole aggregate, so its size is prompt cost
# paid on every task. The base rule test fails a composed aggregate above
# this budget, `dot doctor` warns as a live target nears it, and
# `agent-rules-size` measures a change before it lands; all read the values here
# so they cannot drift apart. The work overlay's aggregate test sources this
# file directly, so it stays free of hook-runtime dependencies and keeps the
# name of the first function.

_dot_agent_rules_budget_bytes() {
  REPLY=20000
}

# Warn from this share of the budget on, so that the next rule lands as a
# deliberate trim instead of a failed rule test.
_dot_agent_rules_budget_warn_percent() {
  REPLY=95
}

_dot_agent_rules_budget_warn_bytes() {
  local budget
  _dot_agent_rules_budget_bytes
  budget=$REPLY
  _dot_agent_rules_budget_warn_percent
  REPLY=$((budget * REPLY / 100))
}

# What an overlay adds to the rules, for machines that lack it: every
# session on a machine with all overlays pays for a rule written anywhere.
# `agent-rules-size` says when an installed overlay adds more than this.
_dot_agent_rules_overlay_allowance_bytes() {
  case $1 in
    dev) REPLY=2600 ;;
    personal) REPLY=2800 ;;
    work) REPLY=2500 ;;
    *) REPLY=0 ;;
  esac
}

# Advisory playbook read limits, measured from runtime behavior: Claude Bash
# previewed output above about 30,000 characters and Muse's native reader
# stopped at 500 lines. A warning calls for reviewing scope and visible reads,
# not an automatic split or a failed publication.
_dot_agent_rules_playbook_warn_bytes() {
  REPLY=25000
}

_dot_agent_rules_playbook_warn_lines() {
  REPLY=400
}
