# Dotfiles Testing

<!-- agent-rule-id: dotfiles-testing-worktree-test-command -->
<!-- agent-rule-trigger: Changing or testing dotfiles -->

For base dotfiles, run `dot test` from the checkout under test and let the
runner auto-detect the source tree, whether that checkout is the live `$HOME` or
a linked git worktree.

An overlay checkout is not detected. There, run
`DOT_TEST_TESTS_DIR=<checkout>/home/.local/lib/dotfiles/tests dot test <suite>`.
Suites that find their code through `DOT_TEST_SOURCE_HOME` still test the
installed code; the overlay's own `test/run`, where it has one, covers them.
Start suites only through the runner, never directly with Bash.

- Do not require callers to set `HOME` to the worktree for ordinary test runs.
- Do not add suite-specific schemes for source-home discovery; use the
  `DOT_TEST_SOURCE_HOME` and `DOT_TEST_HOST_HOME` contract already owned by
  the standalone `dot test` command.
- Ordinary suites should not care whether they are running from the live home or
  a linked worktree. If a suite needs host-installed tools, use the existing
  helpers in `.local/lib/dotfiles/tests/helpers.sh` instead of hard-coding host paths.
- When comparing paths on macOS, canonicalize only assertions that care about
  filesystem identity rather than visible spelling, because `/var` and
  `/private/var` may both appear in the same test run.
