# tmux Panes

<!-- agent-rule-id: global-tmux-pane-operations -->
<!-- agent-rule-trigger: Inspecting or driving a tmux pane or waiting for its agent or shell -->

- Inspect with `capture-pane`, `list-panes`, or `list-windows`. Attach only
  when necessary because a small client shrinks the user's pane size.
- Choose an exact pane ID from `tmux list-panes -a` and pass it to
  `tmux-pane send|read|wait -t %N` every time. Keep the target explicit and
  nonempty.
- Use `tmux-pane send -t %N 'TEXT' --enter --wait agent|prompt` to print the
  reply. For text starting with `-`, put `--` before it and all options before
  the `--`: everything after it is typed. Set `--timeout` below your tool-call
  limit.
- Send `--keys C-c` on its own and the next command in a second send: together,
  a shell at its prompt loses or garbles the command. To replace a line that is
  typed but not entered, use `--keys C-u 'TEXT' --enter`.
- A printed `status=N` on stderr is the command's exit code. Exit 68 means a
  user question or permission prompt. Leave it to the user unless asked to
  answer.
- After exit 124, or after an exit 68 prompt is answered, use the printed
  `marker=` value as `M` in
  `tmux-pane wait -t %N --agent|--prompt --since "$M" --capture`.
