# On-Demand Playbooks

<!-- agent-rule-id: global-on-demand-playbooks -->

Agent-agnostic playbook paths resolve under `~/.config/agent-rules/playbooks.d/`.
Read each matching playbook before the first affected action and skip unrelated
ones. More specific repository-local instructions take precedence.

<!-- agent-rules-sync-playbook-index -->

Report missing or unreadable playbooks and follow core and repository rules
unless the user says to stop.
