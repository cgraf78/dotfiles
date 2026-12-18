# Shell and Commands

<!-- agent-rule-id: global-shell-command-style -->

- Prefer `rg -L` and `fd -L`. Always follow symlinks when searching. List rule
  directories directly if a search returns empty.
- Run separately permitted Bash commands in separate calls to avoid prompts.
  Avoid chaining them with `&&`. Use `git -C <path>` to target a checkout.
- Use file-edit tools for writes so post-edit hooks format, lint, and track
  them. Repo generators, formatters, and VCS commands are allowed. Shell
  writes (including `sed -i`, heredocs, redirection, and temp-file copies)
  are reserved for temp files, remote hosts the edit tools cannot reach,
  files the tools cannot handle (binary, oversized, or rewritten by a hook),
  and single substitutions across too many files to edit individually.
  Format and lint any tracked file written under an exception.
- For verification pipelines, groups, or sequences, preserve and
  inspect the status of every required command.
- Inspect tmux without attaching unless necessary. To drive a pane, use
  `tmux-pane` with an exact `-t %N` and leave prompts to the user unless asked
  to answer. Follow the routed `tools/tmux-panes.md` playbook.
