# shellcheck shell=bash
# Byte budget for one rendered agent-rules target.
#
# Every agent session loads the whole aggregate, so its size is prompt cost
# paid on every task. The base rule test fails a composed aggregate above
# this budget and `dot doctor` warns as a live target nears it; both read the
# value here so the limit and the warning cannot drift apart. The work
# overlay's aggregate test sources this file directly, so it stays free of
# hook-runtime dependencies and keeps this function name.

_dot_agent_rules_budget_bytes() {
  REPLY=20000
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
