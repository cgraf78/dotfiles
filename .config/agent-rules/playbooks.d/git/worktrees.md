# Git Worktrees

<!-- agent-rule-id: git-worktree-default -->
<!-- agent-rule-trigger: Modifying a Git repository -->
<!-- agent-rule-parent: global-engineering-workflow -->

Use isolated git worktrees by default for implementation, refactoring,
debugging, review-fix, and other repo-modifying work so multiple agents can
work in the same repository without colliding.

- Before modifying a Git repo, check whether the current checkout is already an
  isolated worktree by comparing the output of
  `git rev-parse --path-format=absolute --git-dir` and
  `git rev-parse --path-format=absolute --git-common-dir`; also check
  `git rev-parse --show-superproject-working-tree` so submodules are not
  mistaken for worktrees.
- If already in a linked worktree, continue there. Do not create nested or
  redundant worktrees.
- If the agent runtime provides a native worktree or isolated-workspace
  mechanism, prefer that over manual `git worktree add`.
- Otherwise create a project-local worktree for new repo-modifying work,
  normally under `.worktrees/<branch-name>/`, from the latest remote target
  branch selected under the global Git and GitHub rules.
- Before creating a project-local worktree directory, verify `.worktrees/` or
  the chosen worktree directory is ignored. If it is not ignored, use an
  already-ignored or external sibling worktree root. Do not modify ignore policy
  from the non-isolated checkout merely to bootstrap the current task; make a
  desired repository-wide ignore convention its own intentional change from an
  isolated checkout.
- Use descriptive branch names that make concurrent agent work easy to identify.
- Do not create a worktree for read-only inspection, quick command output,
  emergency operational commands, or when the user explicitly asks to work in
  the current checkout.
- If setup or baseline tests are required by the repo, run them inside the
  worktree before making changes and report any pre-existing failures.
- After merge, remove the completed worktree with its merged branch using the
  host's landing or cleanup tooling, or the fallback in the GitHub PR lifecycle
  playbook, not with `git worktree remove` alone, which leaves the branch
  behind. After abandonment, confirm the work is pushed or no longer wanted
  before removing the worktree and deleting its branch, and prune stale
  metadata with `git worktree prune` when appropriate, but only after repairing
  moved worktrees (`git worktree repair <new-path>` from the repository, or
  `git worktree repair` inside the moved checkout), since prune drops a moved
  checkout's registration.
- Rely on the reflog to undo a rebase or other history rewrite. When an
  explicit restore point is worth keeping, create it with
  `git update-ref refs/backup/<YYYYmmdd-HHMMSS>/<branch> <commit>`, never as a
  `backup/*` branch, and delete it with `git update-ref -d` once the rewrite is
  verified. Branch views and cleanup tools ignore that namespace, so a
  forgotten restore point is invisible and keeps its commits alive.
