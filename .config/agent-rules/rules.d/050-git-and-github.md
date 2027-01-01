# Git and GitHub

<!-- agent-rule-id: global-git-github-workflow -->

- Use `gh` for all GitHub operations (PRs, issues, releases).
- For new work, always fetch and base branches on the latest remote target
  branch, using the repository's default branch unless the task specifies
  another base.
- Create new PRs for unrelated or independent changes instead of bundling them
  into an in-flight PR.
- Before pushing a branch to GitHub or creating, updating, monitoring, landing,
  or cleaning up a GitHub pull request, read and follow
  `~/.config/agent-rules/playbooks.d/git/github-pr-lifecycle.md`.
- When asked for a change in the user's own repository, finish it: open the PR,
  review it, watch it to green, and merge it, unless that playbook says to hold
  it. A delegated worker merges only if its brief says so.
