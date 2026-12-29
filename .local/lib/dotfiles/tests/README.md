# Top-Level Dot Test Suites

The standalone Dot provider discovers executable `*-test` scripts from this
directory. The literal CI inventory in `.github/dot-test-suites.txt` lists
every executable suite owned by the top-level repository.

The first command of every suite loads `clean-env.sh`, which starts the suite
again with the variables listed there and no others, so that no test sees a
credential of whoever runs it. Add a new test switch to that list by its exact
name, never a prefix, and never a variable that holds or names a credential.
On Linux, it also starts the suite of an ordinary user without the possibility
to gain privileges, so that `sudo` fails in it, by name and by path. For root,
nothing changes. `dot-release-live-test` does this by itself.
Only the suites that use GitHub for real keep their caller's environment:
`dot-release-live-test` and `ci-only/overlay-profile-stack-test`. So do the
programs that start or surround the suites, such as `android-ci-smoke` and
`profile-fixture-integration`. An overlay names the switches of its own suites
in a `clean-env.sh` of its own.

Suites that only make sense with the resolved CI runtime live in `ci-only/`.
Dot discovers only top-level `*-test` files, so local `dot test` runs never
list them. The inventory still names them, and CI selects them explicitly:
`run-ci` runs a second `dot test` invocation scoped to `ci-only/` alongside the
main one on every shell platform, and prints its report last. The
installed-profile gate only checks that its homes do not discover them. Run one
locally with `DOT_TEST_TESTS_DIR=~/.local/lib/dotfiles/tests/ci-only dot test`; it
skips without the resolved runtime.

The Termux leg runs the top-level suites through `run-ci --top-level` with
`DOT_TEST_JOBS=3`, after `dot update` (which installs the declared tools the
suites use) and `android-ci-smoke`. CI starts them over adb, outside the Termux
app. On a phone they are the app's own processes, and Android kills the whole
app for running too many, so `dot test` runs one suite at a time there. CI installs
Termux's GitHub build, which can execute binaries in app data directly, so it
cannot reproduce the Google Play build's exec shim. The base static suite
therefore rejects a bare `env -i` (use `_env_clean` or `DOT_TEST_ENV_CLEAN`)
and a literal `/usr/bin:/bin` fixture PATH (use `DOT_TEST_SYSTEM_PATH`); a
PATH a test deliberately asserts byte for byte carries a
`# dot-test-portability: literal system PATH` marker on the line above.

This repository tests the always-active base substrate and the profile control
plane: shell startup, Git bootstrap routing, tmux, terminal integration,
agent-rule aggregation, profile selection, ownership, composition, migration,
and footprint measurement. `dotfiles-nvim` and `dotfiles-dev` run their focused
tests and doctor checks in their own CI. Outside the bounded Ubuntu installed-
profile composition gate, top-level CI validates their immutable inventories
without executing those focused suites again.

Exclusive base, editor, dev, and machine-local namespaces are defined once in
`profile-ownership-policy.tsv`. The base boundary suite and coordinated stack
suite both consume that policy, so a capability move cannot leave independent
allowlists to drift. Executable suite ownership remains defined by each
repository's `.github/dot-test-suites.txt` inventory.

Run the CI-owned set through one Dot snapshot resolved from the `main`
checkout (`DOT_STACK_DOT_REVISION`, default `main`). A
`DOT_STACK_DOT_RELEASE_TAG` instead resolves that published release through
the same verification the fleet's provider path applies. CI floats this to
the newest published release (resolved once per job, so every group in the
leg shares the frozen tag; the live suite resolves its own tag by design),
matching what the fleet installs through shdeps; `latest` stays available
as an explicit value wherever a single-shot resolution is acceptable:

```text
.local/lib/dotfiles/tests/stack-dot-runtime control-plane-run-ci -- \
  .local/lib/dotfiles/tests/run-ci-candidate-home \
    .local/lib/dotfiles/tests/with-relay-deps \
      .local/lib/dotfiles/tests/run-ci
.local/lib/dotfiles/tests/stack-dot-runtime profile-fixture-update -- \
  .local/lib/dotfiles/tests/run-ci-candidate-home \
    .local/lib/dotfiles/tests/profile-fixture-integration update
.local/lib/dotfiles/tests/stack-dot-runtime profile-doctor -- \
  .local/lib/dotfiles/tests/run-ci-candidate-home \
    .local/lib/dotfiles/tests/profile-fixture-integration doctor
.local/lib/dotfiles/tests/stack-dot-runtime installed-profile-dot-test -- \
  .local/lib/dotfiles/tests/run-ci-candidate-home \
    .local/lib/dotfiles/tests/profile-fixture-integration test
.local/lib/dotfiles/tests/stack-dot-runtime profile-footprint-fixtures -- \
  .local/lib/dotfiles/tests/run-ci-candidate-home \
    .local/lib/dotfiles/tests/profile-fixture-integration footprint
```

On the conventional platform legs, `with-relay-deps` installs the base
manifest's tmux, Termnav, and tmux-tools through the candidate home's
Shdeps. It verifies the installed tmux and the version reported by a
fresh private server. The profile fixtures use the shared `tmux-pinned`
CI prerequisite because they run with dependency installation disabled.
The main suite checks that its Shdeps install and that prerequisite
select the same release, executable bytes, and reported version. The hook reads
`.config/shdeps/hooks.d/tmux-build.lock` from the checkout during normal
deployment. `TMUX_BUILD_VERSION` names the archive and `TMUX_BUILD_RELEASE`
selects its GitHub release. `TMUX_BUILD_REPORTED_VERSION` is the full version
expected from `tmux -V` and the server's `#{version}` format. Locks with no
reported version field use the upstream version for that check.
Follow the [managed tmux update procedure](https://github.com/cgraf78/actions/blob/main/docs/workflow-api.md#updating-the-managed-tmux-build).
`consumer-ci/sync.sh` updates the generated lock and shared Actions SHA
together. The Actions sync job compares the full generated lock.
`with-relay-deps` exports
`DOT_TEST_REQUIRE_TERMNAV=1`, so tmux-test's nested relay PTY case, its
prefix C-a PTY cases and its agent picker option checks fail instead of
skipping when a provider is missing. Termnav publishes release
binaries for every conventional platform leg. The Termux leg uses the
native tmux package and logs its installed version. It does not require
the relay because Termnav ships no Android x86_64 binary for the CI emulator.

The same flag makes agent-rules-test fail instead of skipping when
tmux-tools' `tmux-pane` is missing: it checks every `tmux-pane` reference in
the rules and playbooks against `tmux-pane --interface`.

`with-relay-deps` also installs git-tools and names it in
`DOT_TEST_GIT_TOOLS_ROOT`, so that worktree-gc-test runs its end-to-end sweep.
Where that variable is set, the suite fails instead of skipping those cases when
it finds no usable git-tools.

The tmux suites settle their tmux once, through `_test_require_tmux` in
`helpers.sh`: without a tmux that meets `tmux.conf`'s `# tmux minimum:`
floor, their real-tmux coverage reports one skip, and every CI job that
installs tmux exports `DOT_TEST_REQUIRE_TMUX=1` so that fails instead.
An explicit `CI_TMUX_FLOOR` must match the documented floor, and
`CI_TMUX_FLOOR_EXACT=1` requires the exact floor release.

SSH config fragments that Eternal Terminal reads check themselves with
`_ssh_et_routes_agree` and `_ssh_config_aliases` in `helpers.sh`. ET 7.0
chooses its own connection's route with a private parser that ignores
`Match` criteria and treats `ProxyJump none` as a host, so overlay suites
compare its emulated route with `ssh -G` for every alias.
`ssh-et-config-test` pins each parser behavior the emulation models.

Emergency rollback: if a broken Dot release reds CI, temporarily set an
explicit tag instead of resolving latest (`DOT_STACK_DOT_RELEASE_TAG` and
`DOT_TEST_DOT_RELEASE_TAG` both accept one; the live suite takes a
literal `LIVE_TAG`) and relax the no-pin assertions in `core/static.sh` and,
in the `dotfiles-nvim` and `dotfiles-dev` overlays, `test/workflow-test`
until latest is healthy again.

Shared CI first checks out the immutable pull-request head, then uses
`run-ci-candidate-home` to clone that commit into Dot's normal separate-Git
layout and create a separate clean source worktree before invoking these
commands. At the start of each invocation, `stack-dot-runtime` resolves Dot
to one commit and every nested command reuses that exact snapshot. The
helper installs Shdeps through that Dot snapshot's trusted
bootstrap record and resolves the current base-owned `agent-rules-sync`
provider. Test fixtures therefore exercise the same current repository set as
`dot update` without depending on a runner's pre-existing dotfiles setup or
maintainer-updated cross-repository SHA files.

The cold bootstrap jobs run under `with-process-dump SECONDS COMMAND`. A
bootstrap that outlives its limit fails with status 124, after the log lists
the processes it left, what each one waits for, and its open files. One known
cause is a runner with a very slow package mirror: look for a package manager
at the end of the process tree before suspecting Dot or Shdeps.

The installed-profile gate runs real unfiltered `dot test --list` discovery
and then executes `dot test` in isolated base, editor, and dev homes. The
update fixture also exercises a dev-to-editor-to-base downgrade, including a
later retry of an initially unavailable optional overlay, managed-link cleanup,
shadow restoration, and preservation of cached checkouts and package state.

The gate lives in the reusable `.github/workflows/installed-profiles.yml`.
This repository runs it against its candidate commit with both overlays at
`main`, every profile, and the footprint budgets. `dotfiles-nvim` and
`dotfiles-dev` call it at `@main` with their own pull request revision through
the `nvim-revision` or `dev-revision` input, so a change that only breaks once
installed beside the other repositories fails before it lands. They narrow the
run with the `profiles` input (`DOT_STACK_PROFILES`, accepted only in test
mode) to the homes their revision changes: `editor dev` for nvim and `dev` for
dev, and turn `footprint` off because the size budgets are base-owned. They
also turn on `lifecycle` (the upgrade/downgrade update fixture plus `dot
doctor` in their homes) and `stack` (`run-ci --ci-only`, the cross-repository
ownership and composition checks), which base CI already runs on every Linux
platform through its shell job. Each selected profile and each extra check
runs as a parallel leg, and the `Installed profiles / Result` check
summarizes them.

The exact candidate checkout, isolated candidate HOME, profile selection, and
ordinary upgrade/downgrade suites are permanent coverage. The footprint
fixture reports exact checkout, configuration, and control-plane payloads for
clean profile homes. It enforces the 500 MiB base and editor-repository
budgets. The installed editor graph remains measured by `dotfiles-nvim` owner
CI. The dev
2.5--4.5 GiB figure is reported as install context rather than a fresh-install
measurement: optional private overlays, host package stores, language/package
caches, and project build outputs stay separate from that estimate.

Individual suites may still be selected with `dot test <name>` during local
development. Tests must use the fixture home supplied by the harness and must
not modify the caller's live home, state, cache, or credentials.
