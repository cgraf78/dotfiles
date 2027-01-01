# Shell and Commands

<!-- agent-rule-id: global-shell-command-style -->

- Never search with `grep -r` or `find`: a guard blocks them. Use `rg -L` and
  `fd -L` (`-L` follows symlinks), and always name the narrowest folder that can
  answer. List rule directories directly if a search returns empty.
- Give every `rg` and `fd` the full path of the file or narrow folder to search,
  also after a `cd`; never `.`, a bare file name or no path.
- Use `git -C <path>` to target a checkout.
- Prefer file-edit tools for tracked files: their hooks format, lint, and track
  the change. After a shell write to a tracked file, run the repository's
  formatter and linter, using `checkrun format` and `checkrun lint` where the
  repository uses them.
- For verification pipelines, groups, or sequences, preserve and
  inspect the status of every required command.
- Inspect tmux without attaching unless necessary. To drive a pane, use
  `tmux-pane` with an exact `-t %N` and leave prompts to the user unless asked
  to answer.
