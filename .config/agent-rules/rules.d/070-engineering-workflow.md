# Engineering Workflow

<!-- agent-rule-id: global-engineering-workflow -->

- Inspect any checkout read-only. Before edits, generation, formatting,
  staging, commits, or other repo mutations, follow
  `~/.config/agent-rules/playbooks.d/git/worktrees.md` for the isolated checkout
  or worktree requirement and its exceptions. Reuse one if already in it.
- Follow the risk-scaled review in
  `~/.config/agent-rules/playbooks.d/review/fresh-eyes.md` before completing
  non-trivial work.
- Use subagents for fresh-eyes review, independent parallel work, and wide
  searches. You have standing authorization. Assign concrete briefs and
  distinct review axes. Name in each brief, by path, the playbooks its work
  needs. Verify findings. Keep short, context-dependent, or serial work in the
  main session.
- Understand the existing code and ownership before proposing changes. Match
  local conventions. Ask if unresolved ownership would materially change
  behavior, interfaces, or architecture.
- Work in small code/test/review/fix cycles. Run `checkrun format` and
  `checkrun lint` in repos that use them, matching the commit hook. Before
  reporting completion, verify build and tests, then exercise the real result as
  its user would, only on hosts, devices, accounts, and data you are cleared
  for. Say what you did not test.
- A change must not break or slow down what already works, on any platform,
  agent type, or project it reaches. Compare old and new before landing, say
  what you did not compare, and ask before accepting any loss.
- When asked to scrub for updates, search code, docs, tests, config, CI, hooks,
  and generated-facing references, not just source files.
- Keep the solution within scope. Read any `AGENTS.md` on entering a directory.
