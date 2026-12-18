# Commit Style

<!-- agent-rule-id: git-commit-message-format -->

Every commit follows this format, including small or obvious changes.

- Use an imperative title with code names in backticks (e.g., "Fix `ds -l`
  showing empty window count").
- Use plain-text `Summary` and `Testing` headings without `##`. Separate
  title and sections with blank lines. In Git, wrap the body at ~72 columns
  with two-space continuation indents.
- Open Summary with intent and rationale. Prefer lowercase bullets for
  details. List what you verified in Testing bullets.
- For shell-sensitive text such as backticks, use your runtime's approved
  editor to write a temp file and pass it to `git commit -F`.
