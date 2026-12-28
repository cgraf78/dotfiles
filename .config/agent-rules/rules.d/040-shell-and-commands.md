# Shell and Commands

<!-- agent-rule-id: global-shell-command-style -->

- Never search with `grep -r` or `find`: a guard blocks them. Use `rg -L` and
  `fd -L` (`-L` follows symlinks), and always name the narrowest folder that can
  answer. List rule directories directly if a search returns empty.
- Give every `rg` and `fd` the full path of the file or narrow folder to search,
  also after a `cd`; never `.`, a bare file name or no path.
- Run Bash commands in separate calls, not chained with `&&`, to avoid prompts.
  Use `git -C <path>` to target a checkout.
- Use file-edit tools for writes so post-edit hooks format, lint, and track
  them. Repo generators, formatters, and VCS commands are allowed. Keep shell
  writes (`sed -i`, heredocs, redirection, copies) for temp files, remote hosts,
  files the tools cannot handle, and one substitution across many files. Then
  format and lint any tracked file they touched.
- For verification pipelines, groups, or sequences, preserve and
  inspect the status of every required command.
- Inspect tmux without attaching unless necessary. To drive a pane, use
  `tmux-pane` with an exact `-t %N` and leave prompts to the user unless asked
  to answer.
