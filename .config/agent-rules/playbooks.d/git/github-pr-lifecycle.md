# GitHub Branch and Pull Request Lifecycle

<!-- agent-rule-id: git-github-pr-lifecycle -->
<!-- agent-rule-trigger: Pushing a branch to GitHub, creating, updating, landing, or cleaning up a GitHub pull request, or monitoring its checks -->
<!-- agent-rule-parent: global-git-github-workflow -->

## Required for every pull request

- **Open it as a draft** where the repository runs CI, once local checks pass
  and the privacy and repository-boundary review is finished, so CI runs while
  expert review continues. Mark it ready when review has no blockers; a draft
  cannot be landed.
- **Write each paragraph and bullet of the description as one line.** GitHub
  shows single newlines as line breaks. Do not paste the commit body, which is
  wrapped; where the squash commit is made from the description, GitHub wraps
  it.
- **Start `## Summary` with a short paragraph**, never a bullet: what changed
  and why.
- **Watch its checks in the background**, with a watcher that wakes you when it
  ends, after creating it and after every push. It is not done, and must not be
  reported green, until they pass on the commit you pushed.

Follow the repository's own contribution, template, and CI conventions where
they differ.

## Commit and push safely

- Confirm the remote URL and default branch first; the task may name another
  base. Pass `--repo <owner/repo>` to `gh` when the directory may be another
  checkout.
- Before updating a pull request, verify that it is still open. If it was merged
  or closed, create a new branch and pull request.
- If the remote target branch has moved, rebase only when the repository requires an
  up-to-date branch or the change is affected, and rerun the affected checks.
- Perform privacy, secret, and repository-boundary reviews silently. Mention
  them in the description only when a result is material to reviewers.
- Amend an unpushed commit instead of stacking a corrective one. It is unpushed
  only if, after a fetch, `git branch -r --contains <commit>` prints nothing.
  When uncommitted changes belong to several existing commits, route them with a
  history-aware tool such as `git absorb-and-rebase`.
- Push fixes in batches, and name the destination:
  `git push <remote> <source>:refs/heads/<destination>`. Then verify that the
  remote branch and the pull request head are the commit you pushed.
- Rewrite a published branch only as repository policy allows, with
  `--force-with-lease=<destination>:<old-oid>`, the remote head you recorded
  before the rewrite, never an unrestricted force push.

## Format the pull request

- Use `## Summary` and `## Testing`. After the opening paragraph, add compact
  bullets for behavior, scope, and constraints when they help. Always list
  material behavior changes beyond the stated target.
- Under `## Testing`, list the exact commands or checks and their outcomes.
  Distinguish passing checks from skips, unavailable checks, and a pull request
  with no GitHub check contexts.
- Add `## Review` only when fresh-eyes or specialist review occurred. Name its
  axes and the material findings addressed.
- Add rollout, risks, dependencies, or breaking changes only when material.
- Leave a blank line after each heading and between paragraphs, lists, and
  sections. Keep secrets and private detail out of public repositories.

## Monitor checks to green

- When an on-demand playbook names this host's pull request watcher, watch and
  judge with it alone. Otherwise wait until
  `gh pr view <pr> --repo <owner/repo> --json headRefOid` shows your commit, run
  `gh pr checks <pr> --repo <owner/repo> --watch --fail-fast --interval 60` in
  the background, then judge by
  `gh pr checks <pr> --repo <owner/repo> --json name,bucket`, not the exit
  status: green means at least one check and every `bucket` is `pass` or
  `skipping`.
- On a failure, first tell a job that never got a runner from a failed test.
  Read the log (`gh run view <run-id> --repo <owner/repo> --log-failed`), fix
  it, push, and watch again.
- With no workflow for the branch, say the local tests are the only
  verification. If checks should run but none appear within about five minutes,
  find out why.
- If you must stop first, report the pull request as pending, not green.

## Land and clean up

- In a repository under the user's own account, merging your own finished pull
  request is part of the work and needs no separate approval. Merge once the
  review in `review/fresh-eyes.md` is done with its blockers fixed, review
  comments on the pull request are handled, a public repository's full diff,
  commits, and pull request text were checked for private content, and the
  checks are green on the current head (or the repository has no CI and local
  tests pass). Leave it open and say why when:
  - the user or a coordinator asked to hold it, or to look at or test it first;
  - merging would trigger something that needs its own approval, such as a
    change to a live system;
  - it changes agent rules or playbooks, permissions, secrets, or repository
    visibility and the user has not confirmed that change;
  - it is a large cutover, or changes interactive behavior the user will want to
    try first;
  - it deletes or migrates data, or needs a decision only the user can make;
  - someone else, or another agent, owns the pull request.
- In any other repository, merge only when the user asks. This covers GitHub
  only: publishing a release and landing in another review system keep their own
  rules.
- Enable auto-merge only when it is part of the repository's established policy
  and you may merge under the rules above.
- If a landing command fails, query the pull request before retrying: the merge
  may have completed before local cleanup failed. Report it merged only when
  `gh pr view <pr> --repo <owner/repo> --json state` says `MERGED`.
- After merge, remove the worktree together with its merged branch, using this
  host's landing or cleanup tooling scoped to that one worktree, from outside
  it. Never run an unscoped worktree removal: it also removes clean worktrees of
  other agents.
- Without such tooling, first run `git -C <path> status --ignored --short`. If
  it lists anything, keep the worktree and report it, since
  `git worktree remove` silently deletes ignored files. Otherwise run
  `git worktree remove <path>` from outside it, never `--force`, then
  `git branch -d <branch>`. If that refuses, leave the branch and report it;
  never use `git branch -D`.
