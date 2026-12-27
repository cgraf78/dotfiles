# shellcheck shell=bash
# static.sh - base repository policy and portability coverage.

dot_core_test_static() {
  local root workflow actions_sha tracked_file output suite_files
  local ignore_root ignore_git_dir
  local -a git_cmd

  echo "=== Base static policy ==="

  root=$REAL_HOME
  git_cmd=(git -C "$root" --git-dir="$root/.dotfiles")
  if ! "${git_cmd[@]}" rev-parse HEAD >/dev/null 2>&1; then
    root=$(cd -P -- "$BIN_DIR/../.." && pwd -P)
    git_cmd=(git -C "$root")
  fi

  _assert_eq "Dot config: declares one Shdeps update policy" 1 \
    "$(awk -F= '$1 == "shdeps_update_policy" { count++ } END { print count + 0 }' \
      "$root/.config/dot/config")"
  _assert_eq "Dot config: follows the latest Shdeps release policy" latest \
    "$(awk -F= '$1 == "shdeps_update_policy" { print $2 }' \
      "$root/.config/dot/config")"
  _assert_eq "Dot config: keeps the built-in base fallback implicit" 0 \
    "$(awk -F= '$1 == "default_profile" { count++ } END { print count + 0 }' \
      "$root/.config/dot/config")"
  _assert_eq "profile selectors: root-global default selects editor" \
    $'version=1\nprofile=editor' \
    "$(<"$root/.config/dot/profile-selectors.d/00-default.conf")"

  actions_sha=$(<"$root/.github/cgraf78-actions.lock")
  if [[ $actions_sha =~ ^[0-9a-f]{40}$ ]]; then
    _pass "CI workflow: actions dependency is locked to a full commit"
  else
    _fail "CI workflow: actions dependency is locked to a full commit"
  fi
  workflow=$(<"$root/.github/workflows/test.yml")
  _assert_contains "CI workflow: uses the locked shared workflow" \
    "shell-ci.yml@$actions_sha" "$workflow"
  _assert_contains "CI workflow: does not bootstrap capability payloads" \
    "setup: none" "$workflow"
  _assert_not_contains "CI workflow: avoids moving Dot setup" \
    "setup: dotfiles" "$workflow"
  # shellcheck disable=SC2016 # Match the literal resolver call shape.
  _assert_contains "CI workflow: resolves the latest Dot release per job" \
    'dot_release_tag="$(_dot_release_latest_tag' "$workflow"
  # shellcheck disable=SC2016 # Match the literal export shape.
  _assert_contains "CI workflow: exports the frozen Dot release tag" \
    'export DOT_STACK_DOT_RELEASE_TAG=$dot_release_tag' "$workflow"
  _assert_contains "CI workflow: sources the Dot release resolver" \
    '. .local/lib/dotfiles/tests/dot-runtime-resolve.sh' "$workflow"
  latest_fn=$(sed -n '/^_dot_release_latest_tag/,/^)/p' \
    "$root/.local/lib/dotfiles/tests/dot-runtime-resolve.sh")
  _assert_contains "Dot resolver: uses the shared latest-release lookup" \
    "capability_dot_release_latest_tag" "$latest_fn"
  _assert_contains "CI workflow: floats single-shot Dot runtimes to latest" \
    "DOT_STACK_DOT_RELEASE_TAG='latest'" "$workflow"
  if grep -Eq "DOT_STACK_DOT_RELEASE_TAG[[:space:]]*[:=][[:space:]]*['\"]?[0-9]{8}-[0-9]{6}-[0-9a-f]{8}" \
    "$root/.github/workflows/test.yml"; then
    _fail "CI workflow: pins a concrete Dot release instead of floating to latest"
  else
    _pass "CI workflow: floats the Dot release instead of pinning a tag"
  fi
  live_test=$(<"$root/.local/lib/dotfiles/tests/dot-release-live-test")
  # shellcheck disable=SC2016 # Match the literal resolver call shape.
  _assert_contains "Live release suite: resolves the latest Dot tag per run" \
    'LIVE_TAG="$(_dot_release_latest_tag' "$live_test"
  _assert_contains "CI workflow: runs only the literal top-level inventory" \
    ".local/lib/dotfiles/tests/run-ci" "$workflow"
  # The nested tmux relay skips without real Termnav and tmux-tools; the
  # platform legs install both and turn that skip into a failure.
  _assert_contains "CI workflow: platform legs require the nested relay providers" \
    $'.local/lib/dotfiles/tests/with-relay-deps \\\n              .local/lib/dotfiles/tests/run-ci' \
    "$workflow"
  # shellcheck disable=SC2016 # Match the literal GitHub Actions expression.
  _assert_contains "CI workflow: selects the event's exact PR head" \
    '${{ github.event.pull_request.head.sha || github.sha }}' "$workflow"
  _assert_contains "CI workflow: detaches conventional jobs to that head" \
    '.local/lib/dotfiles/tests/checkout-ci-candidate' "$workflow"
  _assert_contains "CI workflow: prepares the exact Termux candidate head" \
    'termux-host-command:' "$workflow"
  _assert_contains "CI workflow: Termux runs the top-level suites three at a time" \
    'DOT_TEST_JOBS=3 .local/lib/dotfiles/tests/run-ci --top-level' "$workflow"
  _assert_contains "CI workflow: Termux gives those suites four cores" \
    'termux-cores: 4' "$workflow"
  _assert_contains "CI workflow: every Dot invocation enters the resolved wrapper" \
    "stack-dot-runtime control-plane-run-ci" "$workflow"
  # The cold bootstrap guards the README one-liner on a brand-new host. These
  # checks pin the properties that make it a real fresh host (see the
  # script's header): a job that seeded the public library, stacked a frozen
  # runtime, or resumed before the launcher check stayed green while every new
  # host's first converge broke the Git launcher, and Termux, which ran no
  # fresh bootstrap at all, could not run `dot init` on any phone. Job
  # assertions are scoped to each job, so text in another job can neither
  # satisfy nor mask them.
  cold_script_path=$root/.local/lib/dotfiles/tests/cold-bootstrap
  cold_script=$(<"$cold_script_path")
  _workflow_job() {
    awk -v job="  $1:" '
      $0 == job { inside = 1; print; next }
      inside && /^  [A-Za-z0-9_-]+:$/ { exit }
      inside { print }
    ' "$root/.github/workflows/test.yml"
  }
  cold_job=$(_workflow_job cold-bootstrap)
  cold_termux_job=$(_workflow_job cold-bootstrap-termux)
  # Every platform runs the one script; per-platform copies drift.
  _assert_contains "CI workflow: cold bootstrap runs the shared script" \
    '          .local/lib/dotfiles/tests/cold-bootstrap' "$cold_job"
  # A stalled download otherwise holds the job until its timeout, and a
  # cancelled job's log does not say what it was waiting for.
  # shellcheck disable=SC2016 # Match the literal GitHub Actions expression.
  _assert_contains "CI workflow: cold bootstrap reports what a stall waits for" \
    '          .local/lib/dotfiles/tests/with-process-dump ${{ matrix.limit }}' "$cold_job"
  _assert_contains "CI workflow: cold bootstrap covers Ubuntu" \
    '- name: Ubuntu' "$cold_job"
  _assert_contains "CI workflow: cold bootstrap covers macOS" \
    '- name: macOS' "$cold_job"
  _assert_contains "CI workflow: cold Termux bootstrap runs the shared script" \
    '          .local/lib/dotfiles/tests/cold-bootstrap' "$cold_termux_job"
  _assert_contains "CI workflow: cold Termux bootstrap reports what a stall waits for" \
    '        .local/lib/dotfiles/tests/with-process-dump 600' "$cold_termux_job"
  # A phone has only bash, git and curl before the one-liner.
  _assert_contains "CI workflow: cold Termux bootstrap starts from the base profile" \
    '      profiles: base' "$cold_termux_job"
  for cold_text in "$cold_job" "$cold_termux_job"; do
    _assert_not_contains "CI workflow: cold bootstrap runs for every change" \
      'github.event_name' "$cold_text"
    _assert_not_contains "CI workflow: cold bootstrap stacks no frozen Dot runtime" \
      'stack-dot-runtime' "$cold_text"
  done
  # shellcheck disable=SC2016 # Match the literal script text.
  _assert_contains "cold bootstrap: runs the published installer" \
    'github_raw_download cgraf78/dot main install.sh "$staging/install.sh"' \
    "$cold_script"
  _assert_not_contains "cold bootstrap: seeds no launcher test host" \
    'DOT_TEST_HOST_HOME=' "$cold_script"
  _assert_not_contains "cold bootstrap: stacks no frozen Dot runtime" \
    'stack-dot-runtime' "$cold_script"
  # Each step must appear in this order: bootstrap, fail on GitHub clone,
  # launcher or host-Git failures before any resume can hide them (Shdeps
  # discards clone stderr, so `clone failed` is what a broken launcher
  # leaves), resume once, update, prove the managed public command and
  # library, run Git through the launcher, then diagnose.
  # shellcheck disable=SC2016 # Match the literal script text.
  cold_order=(
    'cat "$staging/install.sh" |'
    '  bash -s -- --init --yes --branch main "file://$origin" 2>&1 |'
    "if grep -E 'could not load launcher helper|clone failed|host Git is unavailable' \"\$log\"; then"
    '  dot init --branch main "file://$origin"'
    'dot update'
    'public_dot=$(command -v dot)'
    'test "$public_dot" = "$HOME/.local/bin/dot"'
    'test "$public_dot" -ef "$HOME/.local/share/cgraf78/dot/dot"'
    'test "$HOME/.local/lib/dot" -ef "$HOME/.local/share/cgraf78/dot/lib/dot/public"'
    'git --version'
    'dot doctor'
  )
  cold_previous=0
  cold_ordered=1
  for cold_step in "${cold_order[@]}"; do
    cold_line=$(grep -nxF -- "$cold_step" <<<"$cold_script" | head -1 | cut -d: -f1)
    if [[ -z $cold_line || $cold_line -le $cold_previous ]]; then
      cold_ordered=0
      break
    fi
    cold_previous=$cold_line
  done
  if [[ $cold_ordered == 1 ]]; then
    _pass "cold bootstrap: checks the launcher before resuming"
  else
    _fail "cold bootstrap: checks the launcher before resuming"
  fi
  # The installed-profile job lives in a reusable workflow so the overlay
  # repositories can run it against their own pull request revisions.
  installed_workflow_file=$root/.github/workflows/installed-profiles.yml
  installed_workflow=$(<"$installed_workflow_file")
  _assert_contains "CI workflow: runs the installed-profile composition gate" \
    "uses: ./.github/workflows/installed-profiles.yml" "$workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expression.
  _assert_contains "CI workflow: tests the candidate base revision" \
    'dotfiles-ref: ${{ github.event.pull_request.head.sha || github.sha }}' "$workflow"
  _assert_contains "installed profiles: callable by overlay repositories" \
    "workflow_call:" "$installed_workflow"
  _assert_contains "installed profiles: checks out the base repository explicitly" \
    "repository: cgraf78/dotfiles" "$installed_workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expressions.
  _assert_contains "installed profiles: installs the requested nvim revision" \
    'DOT_STACK_NVIM_REVISION: ${{ inputs.nvim-revision }}' "$installed_workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expressions.
  _assert_contains "installed profiles: installs the requested dev revision" \
    'DOT_STACK_DEV_REVISION: ${{ inputs.dev-revision }}' "$installed_workflow"
  _assert_contains "CI workflow: executes unfiltered installed profile tests" \
    "group=installed-profile-dot-test" "$installed_workflow"
  # Each profile and the footprint pass run as parallel legs; overlay
  # callers narrow the legs, base CI keeps every profile and the budgets.
  # shellcheck disable=SC2016 # Match the literal workflow shell.
  _assert_contains "installed profiles: one installed home per leg" \
    'export DOT_STACK_PROFILES=$LEG_PROFILE' "$installed_workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expression.
  _assert_contains "installed profiles: legs run in parallel" \
    'leg: ${{ fromJSON(needs.plan.outputs.legs) }}' "$installed_workflow"
  _assert_contains "installed profiles: one leg failure does not cancel the rest" \
    "fail-fast: false" "$installed_workflow"
  _assert_contains "installed profiles: one stable result check" \
    "name: Result" "$installed_workflow"
  _assert_not_contains "CI workflow: base runs every installed profile" \
    "profiles: dev" "$workflow"
  _assert_not_contains "CI workflow: base keeps the footprint budgets" \
    "footprint: false" "$workflow"
  # Base's shell job already runs the lifecycle, doctor, and stack checks on
  # every Linux platform; only overlay callers add those legs.
  _assert_not_contains "CI workflow: base does not repeat the lifecycle legs" \
    "lifecycle: true" "$workflow"
  _assert_not_contains "CI workflow: base does not repeat the stack leg" \
    "stack: true" "$workflow"
  _assert_contains "installed profiles: stack leg runs only the CI-only set" \
    "run-ci --ci-only" "$installed_workflow"
  _assert_contains "installed profile gate rejects a profile subset in chained modes" \
    "DOT_STACK_PROFILES only applies to test and doctor modes" \
    "$(<"$root/.local/lib/dotfiles/tests/profile-fixture-integration")"
  _assert_contains "CI workflow: uses the shared verified release downloader" \
    "uses: cgraf78/actions/.github/actions/download-release-asset@" "$installed_workflow"
  # The version comes from the tested revision, so a change of the pin is tested.
  # shellcheck disable=SC2016 # Match the literal workflow expressions.
  _assert_contains "CI workflow: installs the Neovim that the editor overlay pins" \
    $'repository: neovim/neovim\n          tag: ${{ steps.neovim.outputs.tag }}\n          asset: nvim-linux-x86_64.tar.gz' "$installed_workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expression.
  _assert_contains "CI workflow: reads the pin of the tested editor revision" \
    'NVIM_REVISION: ${{ inputs.nvim-revision }}' "$installed_workflow"
  # shellcheck disable=SC2016 # Match the literal workflow expression.
  nvim_archive_verify_line=$(grep -nF 'sha256: ${{ steps.neovim.outputs.sha256 }}' \
    "$installed_workflow_file" | cut -d: -f1)
  # shellcheck disable=SC2016 # Match the literal workflow shell.
  nvim_extract_line=$(grep -nF '          tar -xzf "$archive"' \
    "$installed_workflow_file" | cut -d: -f1)
  if [[ -n $nvim_archive_verify_line && -n $nvim_extract_line &&
    $nvim_archive_verify_line -lt $nvim_extract_line ]]; then
    _pass "CI workflow: verifies the Neovim archive before extraction"
  else
    _fail "CI workflow: verifies the Neovim archive before extraction"
  fi
  _assert_contains "CI workflow: passes the audited Neovim runtime explicitly" \
    "DOT_STACK_NVIM_BIN:" "$installed_workflow"
  _assert_contains "CI workflow: pins the installed-profile yq release" \
    $'repository: mikefarah/yq\n          tag: v4.53.6\n          asset: yq_linux_amd64' "$installed_workflow"
  _assert_contains "CI workflow: verifies the installed-profile yq binary" \
    "c5f056448f973ae7d39b5401949648a78f2dc1947d6a8eb65be60d5c504b9385" "$installed_workflow"
  _assert_contains "CI workflow: passes the audited yq runtime explicitly" \
    "DOT_STACK_YQ_BIN:" "$installed_workflow"
  _assert_contains "installed profile gate rejects Neovim suite skips" \
    "installed dot test has no Neovim coverage skip" \
    "$(<"$root/.local/lib/dotfiles/tests/profile-fixture-integration")"
  _assert_contains "installed profile gate publishes owner-suite execution logs" \
    "installed-profile-suite-log" \
    "$(<"$root/.local/lib/dotfiles/tests/profile-fixture-integration")"
  _assert_contains "CI workflow: retains full platform coverage" \
    "matrix-set: full" "$workflow"
  _assert_not_contains "CI workflow: forwards no repository secrets" \
    "secrets: inherit" "$workflow"
  _assert_not_contains "installed profiles: forwards no repository secrets" \
    "secrets: inherit" "$installed_workflow"

  _assert_file_exists "client docs: main guide is present" \
    "$root/.local/share/doc/dotfiles/dotfiles.md"
  _assert_file_exists "client docs: test guide is present" \
    "$root/.local/lib/dotfiles/tests/README.md"
  _assert_contains "Karabiner docs: cross-layer policy points to its public owner" \
    "https://github.com/cgraf78/dotfiles-dev/blob/main/home/.config/dot/merge-hooks.d/vscode/keybindings/README.md#macos-physical-key-ownership" \
    "$(<"$root/.config/dot/merge-hooks.d/karabiner/README.md")"

  echo ""
  echo "=== Profile and ignore policy ==="

  # Evaluate the ignore policy in a scratch worktree, not in $root itself:
  # on root accounts a protected directory can be a symlink into the primary
  # account's home (e.g. /root/.config/gh -> /home/chris/.config/gh), and
  # git check-ignore refuses any pathspec beyond a symbolic link outright,
  # which says nothing about the policy. The scratch tree keeps every policy
  # source: the same git dir (info/exclude), the same core.excludesFile, and
  # a copy of each .gitignore along the tested path that is reachable without
  # crossing a symlink. Only the symlinked directory itself is replaced by a
  # plain one, so a missing pattern still fails here.
  ignore_root=$(_tmpdir)
  ignore_git_dir=$("${git_cmd[@]}" rev-parse --absolute-git-dir)
  _ignore_policy_ignores() {
    local path=$1 prefix part
    local -a parts
    prefix=
    # Mirror .gitignore files from $root down to the path's directory,
    # stopping at the first symlinked component: past it, files belong to
    # another account's tree, not to this repository's policy.
    IFS=/ read -r -a parts <<<"${path%/*}"
    for part in "${parts[@]}"; do
      [[ -n $part ]] || continue
      prefix=${prefix:+$prefix/}$part
      [[ ! -L $root/$prefix ]] || break
      if [[ -f $root/$prefix/.gitignore ]]; then
        mkdir -p "$ignore_root/$prefix"
        cp "$root/$prefix/.gitignore" "$ignore_root/$prefix/.gitignore"
      fi
    done
    if [[ -f $root/.gitignore ]]; then
      cp "$root/.gitignore" "$ignore_root/.gitignore"
    fi
    "${git_cmd[0]}" -C "$ignore_root" --git-dir="$ignore_git_dir" \
      --work-tree="$ignore_root" \
      -c core.excludesFile="$root/.config/dot/merge-hooks.d/ignore/ignore.d/10-patterns.gitignore" \
      check-ignore --no-index -q "$path"
  }

  if _ignore_policy_ignores \
    .config/dot/profile-selectors.local.d/90-local.conf; then
    _pass "profile selectors: machine-local directory is ignored"
  else
    _fail "profile selectors: machine-local directory is ignored"
  fi
  if _ignore_policy_ignores .config/dot/profiles.d/base.conf; then
    _fail "profile selectors: tracked profile definitions remain visible"
  else
    _pass "profile selectors: tracked profile definitions remain visible"
  fi

  for tracked_file in \
    .ssh/id_ed25519 \
    .ssh/dotfiles-deploy \
    .ssh/dotfiles-personal-deploy \
    .ssh/dotfiles-work-deploy \
    .config/gh/hosts.yml \
    .config/gh/github-pat; do
    if _ignore_policy_ignores "$tracked_file"; then
      _pass "ignore policy protects $tracked_file"
    else
      _fail "ignore policy protects $tracked_file"
    fi
  done

  echo ""
  echo "=== Shell portability ==="

  _assert_contains "shellcheck: typed inventory includes the CI entry point" \
    $'program\t.local/lib/dotfiles/tests/run-ci' \
    "$(<"$root/.github/shellcheck-files.txt")"

  output=$(
    python3 - "$root" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
blocked = (
    "/mnt/c/Users/chris",
    "/mnt/c/Users/Chris",
    "/mnt/c/Users/cgraf",
    "C:\\Users\\chris",
    "C:\\Users\\Chris",
    "C:\\Users\\cgraf",
    "/home/chris",
    "/home/cgraf",
)
for rel in (".bashrc", ".bash_profile", ".profile", ".zshenv", ".zshrc"):
    path = root / rel
    if not path.is_file():
        continue
    for number, line in enumerate(path.read_text(errors="ignore").splitlines(), 1):
        for literal in blocked:
            if literal in line:
                print(f"{rel}:{number}:{literal}")
PY
  )
  _assert_eq "account portability: shell entry points avoid local usernames" \
    '' "$output"

  # Termux portability for the suites themselves. A bare `env -i` drops the
  # libtermux-exec LD_PRELOAD that Termux's Google Play build needs for every
  # nested exec, and a literal /usr/bin:/bin fixture PATH has no userland
  # under Termux; CI's Termux build reproduces neither, so guard statically.
  # helpers.sh owns DOT_TEST_ENV_CLEAN and DOT_TEST_SYSTEM_PATH. A deliberate
  # literal PATH (one a test asserts byte for byte) carries the marker on the
  # line above. ci-only/ runs only on Linux CI runners.
  # An unlistable tree (for example Git's dubious-ownership refusal in a
  # container) must fail rather than pass having scanned nothing.
  suite_files=$("${git_cmd[@]}" -c safe.directory="$root" \
    ls-files -- .local/lib/dotfiles/tests) || suite_files=''
  output=$(
    python3 - "$root" "$suite_files" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
# Built by concatenation so this scanner never matches its own source.
clear_env = re.compile(r"\benv" + r" -i\b")
system_path = "/usr/bin" + ":/bin"
marker = "dot-test-portability:" + " literal system PATH"
owner = ".local/lib/dotfiles/tests/helpers.sh"
starter = ".local/lib/dotfiles/tests/clean-env.sh"
if owner not in sys.argv[2].splitlines():
    print("could not list the tracked suite files")

for rel in sys.argv[2].splitlines():
    if not rel or "/ci-only/" in rel or rel.endswith((".md", ".tsv", ".py", ".awk")):
        continue
    path = root / rel
    if not path.is_file() or path.is_symlink():
        continue
    lines = path.read_text(errors="ignore").splitlines()
    for number, line in enumerate(lines, 1):
        code = line.lstrip()
        if code.startswith("#"):
            continue
        if rel == owner and code.startswith(("DOT_TEST_ENV_CLEAN=", "DOT_TEST_SYSTEM_PATH=")):
            continue
        # It starts every suite, and keeps that library by itself.
        if rel == starter and code.startswith("exec env"):
            continue
        if clear_env.search(line):
            print(f"{rel}:{number}: clears the environment without DOT_TEST_ENV_CLEAN")
        if system_path in line and not (number > 1 and marker in lines[number - 2]):
            print(f"{rel}:{number}: literal {system_path}; use DOT_TEST_SYSTEM_PATH")
PY
  )
  _assert_eq "Termux portability: suites use the shared clean env and system PATH" \
    '' "$output"

  if command -v zsh >/dev/null 2>&1; then
    if zsh -n "$root/.zshenv" "$root/.zprofile" "$root/.zshrc"; then
      _pass "zsh syntax: base entry points parse"
    else
      _fail "zsh syntax: base entry points parse"
    fi
  else
    _pass "zsh syntax: zsh unavailable, skipped"
  fi

  _assert_contains "shell loader: base environment directory is stable" \
    '/.config/shell/env.d' "$(<"$root/.local/lib/dotfiles/shell-loader.sh")"
  _assert_contains "bash entry point: base interactive directory is stable" \
    '/.config/shell/interactive.d' "$(<"$root/.bashrc")"
  _assert_contains "zsh entry point: base interactive directory is stable" \
    '/.config/shell/interactive.d' "$(<"$root/.zshrc")"
}
