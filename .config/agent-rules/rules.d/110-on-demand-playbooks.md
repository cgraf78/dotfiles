# On-Demand Playbooks

<!-- agent-rule-id: global-on-demand-playbooks -->

Agent-agnostic playbook paths resolve under `~/.config/agent-rules/playbooks.d/`.
Read each matching playbook before the first affected action and skip unrelated
ones. Read playbooks in separate tool calls so combined output cannot hide
instructions. If a read is truncated, retrieve the missing text before acting.
A compaction removes playbook text: read a matching playbook again, whole,
before the next action it covers unless the runtime explicitly restores its
complete, current text. A restored path, preview, or truncated text requires
a full reread. When you summarize for a compaction, list by path the playbooks
the next steps need. More specific repository-local conventions take precedence
over general workflow preferences within user authorization and global safety
boundaries.

<!-- agent-rules-sync-playbook-index -->

Report missing or unreadable playbooks and follow core and repository rules
unless the user says to stop.
