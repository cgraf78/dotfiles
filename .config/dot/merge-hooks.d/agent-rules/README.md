# Agent Rule Policy

This directory contains dotfiles-specific orchestration policy for the
standalone
[`agent-rules-sync`](https://github.com/cgraf78/agent-rules-sync) provider. The
split is intentional:

- `~/.config/agent-rules/` owns the actual rule and playbook prose;
- dotfiles owns overlay trust, source ordering, and the target profile selected
  for this fleet;
- `agent-rules-sync` owns generic manifest validation, playbook-route rendering,
  target adapters, managed-block publication, migration, stale cleanup, and
  uninstall behavior.

The small `agent-rules.sh` merge hook resolves the active families and trusted
playbooks into a versioned TSV manifest, writes it privately and atomically to
`$XDG_STATE_HOME/dot/agent-rules-sync-manifest-v1.tsv`, then runs
`agent-rules-sync --manifest`.
The manifest contains paths and routes rather than copying rule or playbook
prose. It is generated machine state, not a user-maintained config file.

Agent-specific merge hooks such as `claude`, `codex`, `muse`, `opencode`,
and `grok` remain separate. They own settings, permissions,
profiles, and AgentGuard integration; this provider only publishes shared
rule documents, including Grok's native home rules file at
`$HOME/.grok/rules/agent-rules.md`. The Grok AgentGuard merge hook lives in
the public dev overlay, not this rules publisher.

## Content Inputs

`~/.config/agent-rules/rules.d/` contains concise, always-loaded Markdown
fragments. Active files are concatenated in family order by the provider. Use
three-digit numeric prefixes to make ordering explicit, and keep each
`agent-rule-id` unique across rules and playbooks.

Task-specific detail belongs in `~/.config/agent-rules/playbooks.d/`. The one
on-demand routing fragment contains
`<!-- agent-rules-sync-playbook-index -->`; the provider replaces that marker with
the ordered trigger and route list. Each playbook must declare exactly one
non-empty `<!-- agent-rule-trigger: ... -->` in its opening metadata block.
Playbook bodies are routed but are not copied into the always-loaded aggregate.

Overlay repositories may add ordered fragments or use `.replace` groups when a
rule family must be mutually exclusive. Dotfiles validates that playbooks are
tracked base files or exact links authorized by an active overlay before it
places them in the provider manifest.

## Target Policy

`targets.d/` selects the runtime files that receive the generated aggregate.
Each active `*.txt` file is a newline-delimited list of target files. Supported
path forms are absolute paths, `$HOME/...`, and `~/...`; the legacy `*.conf`
suffix remains accepted for existing overlays. The hook fails on a line in
another form, on a link to nothing, and when no target or no rule is found at
all. It then keeps the rules as they are: otherwise an agent would lose its
rules over a typing error.

Use a `.replace` group for mutually exclusive machine profiles. Dotfiles
resolves these entries to absolute `target-file` records. The provider then
preserves unmanaged text, writes private files atomically, and removes only its
own managed blocks when a target becomes stale.

## Agent Presence

`agents.d/*.txt` says which agent reads each target and how to tell that the
agent is on this host. Every active file adds rows, so an overlay can add a
location without changing this repository; `.replace` groups do not apply here.
A row is `<agent> <kind> <value>`; comments need a line of their own.

| Kind | Meaning |
| --- | --- |
| `target` | The agent that reads this target file. |
| `command` | The agent is present when this command is on `PATH`. |
| `path` | The agent is present when this path or glob pattern exists. Use it for editor extensions, applications, and commands that cron's `PATH` does not have. |
| `ignore` | A program found at this path does not count, for example a wrapper that dotfiles installs itself. |

The hook then treats each target in `targets.d/` like this:

- no `target` row: always write it, because no single agent owns the file;
- present: write it;
- absent on two updates in a row: stop selecting it, so the provider removes
  its block and a file or directory that is then empty. One miss is not enough,
  because an agent disappears for a moment while its package manager replaces
  it;
- unsure: leave it as it is. This applies to an agent without a `command` or
  `path` row, one that no update has found yet, one whose known location cannot
  be judged, and containers, which can share the home of a host that has the
  agent. A location cannot be judged when its directory cannot be searched, when
  a dangling link is left there, or when it is outside the home and the whole
  directory is missing, which can be a volume that is not mounted.

A command that is not on `PATH` does not make its agent absent, because cron or
a plain `ssh` command can have a shorter `PATH` than a terminal. Each update
records where it found an agent, `# agent-seen` in the manifest. The agent is
present while something is there, even when it is not on `PATH`, and absent only
when it is gone from every recorded place. Files can stay behind for that
reason: those of an agent that was removed before an update had recorded it, or
whose location cannot be judged. Remove them yourself then.

A file you delete yourself does not come back while its agent is absent or
unsure.

Another hook that writes files for one agent uses the same answers from
`lib/agent-presence.sh`, after `_dot_agent_load`: it creates files when
`_dot_agent_presence` returns 0, removes its own files when `_dot_agent_gone`
succeeds, and otherwise leaves them. Every update records each absent agent in
the manifest, `# agent-missing` first and `# agent-gone` from the second miss in
a row, also for agents without a target here.

An unreadable or malformed file fails the hook and keeps the last rules. An
agent's config directory is never a sign that the agent is installed, because
other hooks write there too. An agent installed later gets its rules at the
next update.

To add an agent, add its path to `targets.d/` and its rows here.

Generated runtime rule files and the resolved manifest are outputs. Edit prose
under `~/.config/agent-rules/` or target policy here, then run `dot update` and
the relevant dotfiles tests. The source-tree README documents rule and playbook
formats in detail.
