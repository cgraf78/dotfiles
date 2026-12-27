#!/usr/bin/env bash
# helpers.sh — shared test framework for dotfiles tests.
#
# Source this file from test scripts to get assertion helpers,
# temp directory management, and a summary reporter.
#
# Usage:
#   . "$(dirname "$0")/clean-env.sh" || exit 1
#   . "${BASH_SOURCE[0]%/*}/helpers.sh" || exit 1
#   _assert_eq "description" "expected" "actual"
#   ...
#   _test_summary  # prints results, exits 0 or 1

PASS=0
FAIL=0
CLEANUP_DIRS=()

# Mark every suite, including suites run directly, so code that can reach
# outside the mock HOME can avoid touching the real host during WSL tests.
export DOT_TEST=1

# Tests import Python helpers directly from dot-managed config directories.
# Bytecode caches there look like stale user config after test runs, so keep
# tests from writing __pycache__ beside source fixtures.
export PYTHONDONTWRITEBYTECODE=1

# Drop the startup-file hooks a live shell exports: BASH_ENV makes every
# nested non-interactive bash load the user's env.d, and ENV does the same for
# interactive sh. Fixture children run with a stub PATH or HOME, so inheriting
# them loads the live environment into code under test, and a stub for a
# command env.d itself runs (a `#!/usr/bin/env bash` uname) recurses without
# end. Tests of startup files pass BASH_ENV or ENV to the child under test.
# The suite shell itself has already loaded env.d at startup, and zsh children
# still read $HOME/.zshenv, so use a fixture HOME or `zsh -f` where it matters.
unset BASH_ENV ENV
# Names the developer's token file; no suite may authenticate with it.
unset SHDEPS_GITHUB_TOKEN_FILE

# Whether the suite runs inside Termux on Android. The PREFIX spelling is the
# same signal android-ci-smoke and the runtime resolver use.
_test_on_termux() {
  [[ ${PREFIX:-} == *com.termux*/usr ]]
}

# Variables a cleared environment must keep for the platform to exec at all.
# Termux's Google Play build cannot execute binaries in app data directly:
# libtermux-exec, loaded through LD_PRELOAD, routes every exec through the
# system linker. A child started with `env -i` still launches (its parent is
# preloaded), but each exec it makes fails with EACCES. Only that library is
# kept, so a caller's own LD_PRELOAD never leaks into a hermetic fixture.
#
# DOT_TEST_ENV_CLEAN is the argv prefix to use instead of a bare `env -i`
# wherever a fixture needs an empty environment. It is a plain argv, not only
# a function, so launchers such as `os.execvp` and generated stub scripts that
# `exec` it can use it too.
DOT_TEST_ENV_CLEAN=(env -i)
# LD_PRELOAD is a colon- or space-separated list; keep only its exec shim.
IFS=': ' read -r -a _dot_test_preloads <<<"${LD_PRELOAD:-}"
for _dot_test_preload in ${_dot_test_preloads[@]+"${_dot_test_preloads[@]}"}; do
  if [[ $_dot_test_preload == /*/libtermux-exec*.so ]]; then
    DOT_TEST_ENV_CLEAN+=("LD_PRELOAD=$_dot_test_preload")
    break
  fi
done
unset _dot_test_preload _dot_test_preloads

# Run "$@" under DOT_TEST_ENV_CLEAN.
_env_clean() {
  "${DOT_TEST_ENV_CLEAN[@]}" "$@"
}

# The system userland a fixture PATH ends with. Termux has no userland of its
# own under /usr/bin or /bin (/bin is Android's toybox), so its tools live in
# $PREFIX/bin; Bash searches PATH itself, so libtermux-exec's /usr/bin
# remapping does not help there.
DOT_TEST_SYSTEM_PATH=/usr/bin:/bin
_test_on_termux && DOT_TEST_SYSTEM_PATH=$PREFIX/bin:$DOT_TEST_SYSTEM_PATH

# `dot test` sets DOT_TEST_STYLE=1 for child suites when styled output is
# appropriate. Individual suites keep exporting NO_COLOR for deterministic tool
# output, so this opt-in is separate from NO_COLOR and only affects our harness
# status lines.
_DOT_TEST_PRETTY=false
[[ "${DOT_TEST_STYLE:-0}" = 1 ]] && _DOT_TEST_PRETTY=true

_test_style() {
  local color="$1"
  shift
  if $_DOT_TEST_PRETTY; then
    local sgr
    case "$color" in
      green) sgr='38;2;63;185;80' ;;
      red) sgr='38;2;248;81;73' ;;
      yellow) sgr='38;2;210;153;34' ;;
      dim) sgr='38;2;139;148;158' ;;
      bold) sgr='1' ;;
      *) sgr='0' ;;
    esac
    printf '\033[%sm%s\033[0m\n' "$sgr" "$*"
  else
    echo "$*"
  fi
}

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

_pass() {
  PASS=$((PASS + 1))
  if $_DOT_TEST_PRETTY; then
    _test_style green "  ✓ $1"
  else
    echo "  PASS: $1"
  fi
}
_fail() {
  FAIL=$((FAIL + 1))
  if $_DOT_TEST_PRETTY; then
    _test_style red "  ✗ $1" >&2
  else
    echo "  FAIL: $1" >&2
  fi
}

_assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected '$expected', got '$actual')"
  fi
}

# Canonicalize a path for tests that care about filesystem identity rather than
# the exact spelling returned by macOS or libuv. In particular, temporary paths
# under /var may be reported as /private/var by some tools.
_test_realpath() {
  local path="$1"
  realpath "$path" 2>/dev/null || printf '%s\n' "$path"
}

# `dot test` gives every suite empty config and data folders. Suites that start
# real editor/tool processes call this to use the host's installed tool data
# and the config of the source tree, from the live HOME as from a worktree.
# Writable cache/state roots remain suite-local when dot test supplies them;
# this prevents editor smoke tests from modifying either checkout.
_test_use_host_runtime_dirs() {
  XDG_CONFIG_HOME="$DOT_TEST_SOURCE_HOME/.config"
  XDG_DATA_HOME="${DOT_TEST_HOST_HOME:-$DOT_TEST_SOURCE_HOME}/.local/share"
  export XDG_CONFIG_HOME XDG_DATA_HOME
}

# Suites that execute host-installed binaries from a worktree HOME sometimes
# need the matching host shdeps tree too. Keep this opt-in instead of exporting
# shdeps from dot test globally: several low-level tests intentionally provide
# fixture SHDEPS_DIR/SHDEPS_GIT_DEV_DIR values and must not be overridden.
_test_use_host_shdeps() {
  local dependency_home="${DOT_TEST_HOST_HOME:-$DOT_TEST_SOURCE_HOME}"

  [[ -n "$dependency_home" ]] || return 0
  SHDEPS_CONF_DIR="$dependency_home/.config/shdeps"
  SHDEPS_HOOKS_DIR="$dependency_home/.config/shdeps/hooks.d"
  SHDEPS_STATE_DIR="$dependency_home/.local/state/shdeps"
  SHDEPS_INSTALL_DIR="$dependency_home/.local/share"
  SHDEPS_BIN_DIR="$dependency_home/.local/bin"
  SHDEPS_GIT_DEV_DIR="$dependency_home/git"
  export SHDEPS_CONF_DIR SHDEPS_HOOKS_DIR SHDEPS_STATE_DIR
  export SHDEPS_INSTALL_DIR SHDEPS_BIN_DIR SHDEPS_GIT_DEV_DIR
  unset SHDEPS_TEST_PLATFORM SHDEPS_TEST_HOST

  unset SHDEPS_LIB SHDEPS_DIR SHDEPS_LUA_DIR
  if [[ -f "$dependency_home/git/shdeps/shdeps.sh" ]]; then
    export SHDEPS_LIB="$dependency_home/git/shdeps/shdeps.sh"
    export SHDEPS_LUA_DIR="$dependency_home/git/shdeps/lua"
  elif [[ -f "$dependency_home/.local/share/shdeps/shdeps.sh" ]]; then
    export SHDEPS_DIR="$dependency_home/.local/share/shdeps"
    export SHDEPS_LUA_DIR="$dependency_home/.local/share/shdeps/lua"
  fi
}

_test_dot_root() {
  local host_home=${DOT_TEST_HOST_HOME:-$DOT_TEST_SOURCE_HOME} candidate

  for candidate in \
    "${DOT_TEST_DOT_ROOT:-}" \
    "$host_home/git/dot" \
    "$host_home/.local/share/cgraf78/dot"; do
    [[ -n $candidate ]] || continue
    # Checkouts and release roots gate on the versioned public runtime (both
    # ship it). Releases additionally satisfy the native-binary-plus-xdg shape.
    if [[ -r $candidate/lib/dot/public/hook-runtime-v1/hook-api.sh ||
      (-x $candidate/dot && ! -L $candidate/dot &&
      -r $candidate/lib/dot/public/xdg.sh) ]]; then
      (cd -P -- "$candidate" && pwd -P)
      return
    fi
  done
  return 1
}

# Print the versioned public hook-runtime library directory for a resolved
# Dot root.
_test_dot_lib_dir() {
  local dot_root=${1:-}
  [[ -n $dot_root ]] || return 1
  printf '%s\n' "$dot_root/lib/dot/public/hook-runtime-v1"
}

# Print the Dot binary for a resolved root: checkouts keep bin/dot (the
# Rust-port checkout adapter lives there too); releases carry dot at top.
_test_dot_bin() {
  local dot_root=${1:-} bin
  [[ -n $dot_root ]] || return 1
  for bin in "$dot_root/bin/dot" "$dot_root/dot"; do
    if [[ -x $bin && ! -L $bin && ! -d $bin ]]; then
      printf '%s\n' "$bin"
      return 0
    fi
  done
  return 1
}

# Source the public XDG API plus the merge-extension API files. This is the
# single sourcing list shared by the in-process merge
# loader and the core fixture initializer below.
_test_dot_source_merge_api() {
  local dot_root=${1:-} lib_dir file
  [[ -n $dot_root && -r $dot_root/lib/dot/public/xdg.sh ]] || return 1
  lib_dir=$(_test_dot_lib_dir "$dot_root") || return 1
  # shellcheck source=/dev/null
  . "$dot_root/lib/dot/public/xdg.sh" || return 1
  # shellcheck disable=SC1090 # Members of the resolved runtime directory.
  for file in log.sh temp.sh merge-block.sh families.sh merge-hooks.sh \
    extension-trust.sh repos/overlays.sh hook-api.sh; do
    [[ -r $lib_dir/$file ]] || return 1
    # shellcheck source=/dev/null
    . "$lib_dir/$file" || return 1
  done
}

# Load the public merge-extension API for tests that exercise client policy
# functions directly. Production still executes hooks in isolated workers;
# these unit tests intentionally keep the functions in-process so they can
# probe narrow adapters and failure paths without duplicating engine code.
_test_load_dot_merge_api() {
  local source_home=${DOT_TEST_SOURCE_HOME:-$HOME} dot_root

  dot_root=$(_test_dot_root) || return 1
  DOT_SOURCE_ROOT=$dot_root
  DOT_EXTENSIONS_DIR=$source_home/.local/lib/dotfiles
  export DOT_SOURCE_ROOT DOT_EXTENSIONS_DIR

  _test_dot_source_merge_api "$dot_root"
}

# Load the standalone doctor extension API plus the dotfiles-owned application
# checks for focused in-process tests. Production still runs each extension in
# a fresh worker; these tests exercise the client policy helpers without
# importing private coordinator state.
#
# Args: $1 = extension home (required). There is deliberately no HOME
# fallback: the default result file lives under this root and the loader
# truncates it, so an implicit live or source HOME would be written to.
_test_load_dot_doctor_api() {
  local extension_home=${1:-} dot_root module
  local lib_dir

  if [[ -z $extension_home ]]; then
    echo "test harness: _test_load_dot_doctor_api requires an extension home" >&2
    return 2
  fi

  dot_root=$(_test_dot_root) || return 1
  DOT_SOURCE_ROOT=$dot_root
  DOT_EXTENSIONS_DIR=$extension_home/.local/lib/dotfiles
  DOT_DOCTOR_RESULT_FILE=${DOT_DOCTOR_RESULT_FILE:-$extension_home/.doctor-results.tsv}
  # The doctor API runs every bounded command through this program. `dot test`
  # exports it; without it, a suite run by hand would see each command fail
  # with status 125.
  DOT_RUN_BOUNDED=${DOT_RUN_BOUNDED:-$dot_root/lib/dot/public/run-bounded-v1}
  export DOT_SOURCE_ROOT DOT_EXTENSIONS_DIR DOT_RUN_BOUNDED
  export DOT_DOCTOR_RESULT_FILE
  : >"$DOT_DOCTOR_RESULT_FILE"

  lib_dir=$(_test_dot_lib_dir "$dot_root") || return 1
  # shellcheck source=/dev/null
  . "$dot_root/lib/dot/public/xdg.sh" || return 1
  # shellcheck disable=SC1090 # Members of the resolved runtime directory.
  for module in extension-trust.sh doctor-api.sh; do
    [[ -r $lib_dir/$module ]] || return 1
    # shellcheck source=/dev/null
    . "$lib_dir/$module" || return 1
  done
  dot_doctor_source doctor.d/lib/compat.sh || return 1
  for module in agent-rules cron integrations shell tools; do
    dot_doctor_source "doctor.d/lib/$module.sh" || return 1
  done
}

# Print a directory to put on PATH so that `git` runs the given executable.
_test_git_bin_dir() {
  local git=$1 dir

  # macOS's /usr/bin/git is a shim that looks up the active developer tools on
  # every call, which takes longer than most Git commands of a fixture. Use the
  # binary behind it. That binary cannot find its subcommands through a link,
  # so its own directory goes on PATH.
  if [[ ${OSTYPE:-} == darwin* && $git == /usr/bin/git ]]; then
    dir=$(env -u GIT_EXEC_PATH "$git" --exec-path 2>/dev/null) || dir=
    if [[ $dir == /* && -x $dir/git ]]; then
      printf '%s\n' "$dir"
      return 0
    fi
  fi
  dir=$(_mock_bin) || return 1
  ln -s "$git" "$dir/git" || return 1
  printf '%s\n' "$dir"
}

# Suites that exercise higher-level editor or dependency policy should not
# accidentally use a site-specific Git wrapper. By default the selected Git is
# first on PATH. The after-dotfiles mode keeps the tracked launcher first while
# making the selected Git its immediate backend, preserving integration
# coverage without invoking later site wrappers.
_test_prefer_system_git() {
  local mode="${1:-first}" candidate git_bin source_bin path_entry
  local -a candidates=()

  [[ "$mode" = first || "$mode" = after-dotfiles ]] || {
    echo "test harness: invalid system Git mode: $mode" >&2
    return 2
  }

  [[ -z "${DOT_TEST_SYSTEM_GIT:-}" ]] || candidates+=("$DOT_TEST_SYSTEM_GIT")
  candidates+=(/usr/bin/git /bin/git /opt/homebrew/bin/git)
  [[ -z "${PREFIX:-}" ]] || candidates+=("$PREFIX/bin/git")
  while IFS= read -r path_entry; do
    candidates+=("$path_entry")
  done < <(type -P -a git 2>/dev/null)

  source_bin="${DOT_TEST_SOURCE_HOME:-$HOME}/.local/bin"
  for candidate in "${candidates[@]}"; do
    [[ -x "$candidate" && ! -d "$candidate" ]] || continue
    [[ "$candidate" != "$source_bin/git" ]] || continue
    git_bin=$(_test_git_bin_dir "$candidate") || return 1
    if [[ "$mode" = after-dotfiles ]]; then
      case "$PATH" in
        "$source_bin") PATH="$source_bin:$git_bin" ;;
        "$source_bin:"*) PATH="$source_bin:$git_bin:${PATH#"$source_bin:"}" ;;
        *) PATH="$source_bin:$git_bin:$PATH" ;;
      esac
    else
      PATH="$git_bin:$PATH"
    fi
    export PATH
    return 0
  done

  echo "test harness: could not find a system Git executable" >&2
  return 1
}

# Address the same base source in installed HOME and in an ordinary linked
# worktree. Ownership fixtures can select a controlled Git for either form.
_test_base_git() {
  local source=$1
  shift
  if [[ -d "$source/.dotfiles" ]]; then
    command git -C "$source" --git-dir="$source/.dotfiles" --work-tree="$source" "$@"
  else
    command git -C "$source" "$@"
  fi
}

# Core/bootstrap suites need the current shdeps implementation, but sourcing a
# development checkout lets its bootstrap pull and rebuild that shared checkout.
# Copy only the sourceable surface and resolved binary into this suite's temp
# root so parallel tests cannot mutate or race user-owned shdeps state.
_test_prepare_shdeps_snapshot() {
  local home source_dir="" binary="" candidate snapshot optional
  local head="" version="" git_root="" source_root=""

  for home in "$@"; do
    [[ -n "$home" ]] || continue
    for candidate in "$home/git/shdeps" "$home/.local/share/shdeps"; do
      if [[ -f "$candidate/install.sh" && -f "$candidate/shdeps.sh" ]]; then
        source_dir="$candidate"
        break 2
      fi
    done
  done
  if [[ -z "$source_dir" ]]; then
    echo "dot test: no shdeps implementation available for an isolated snapshot" >&2
    return 1
  fi

  source_root=$(cd -P -- "$source_dir" 2>/dev/null && pwd) || return 1
  git_root=$(git -C "$source_dir" rev-parse --show-toplevel 2>/dev/null || true)
  if [[ -n "$git_root" ]]; then
    git_root=$(cd -P -- "$git_root" 2>/dev/null && pwd) || return 1
  fi
  if [[ "$git_root" == "$source_root" ]]; then
    # A development checkout is authoritative. Never silently combine its
    # current shell API with an older installed binary or fallback release.
    head=$(git -C "$source_dir" rev-parse --short=8 HEAD 2>/dev/null) || {
      echo "dot test: could not resolve shdeps checkout HEAD: $source_dir" >&2
      return 1
    }
    for candidate in \
      "$source_dir/shdeps" \
      "$source_dir/target/release/shdeps" \
      "$source_dir/target/debug/shdeps"; do
      [[ -x "$candidate" ]] || continue
      version=$("$candidate" version 2>/dev/null || true)
      if [[ "$version" == *"$head"* ]]; then
        binary="$candidate"
        break
      fi
    done
  else
    for candidate in \
      "$source_dir/shdeps" \
      "$source_dir/target/release/shdeps" \
      "$source_dir/target/debug/shdeps"; do
      if [[ -x "$candidate" ]]; then
        binary="$candidate"
        break
      fi
    done
  fi
  if [[ -z "$binary" ]]; then
    if [[ -n "$head" ]]; then
      echo "dot test: shdeps checkout has no binary for HEAD $head; run cargo build --release --locked in $source_dir" >&2
    else
      echo "dot test: shdeps implementation has no runnable binary: $source_dir" >&2
    fi
    return 1
  fi

  snapshot=$(_tmpdir) || return 1
  cp "$source_dir/install.sh" "$source_dir/shdeps.sh" "$snapshot/" || return 1
  cp -L "$binary" "$snapshot/shdeps" || return 1
  chmod +x "$snapshot/shdeps" || return 1
  # Keep the isolated payload coherent with the public installer surface. In
  # particular, current install.sh publishes the Lua tree during activation;
  # omitting it would make snapshot-backed tests exercise an impossible release.
  for optional in completions lua man; do
    [[ -e "$source_dir/$optional" ]] || continue
    cp -R "$source_dir/$optional" "$snapshot/" || return 1
  done

  DOT_TEST_SHDEPS_SNAPSHOT="$snapshot"
  SHDEPS_LIB="$snapshot/shdeps.sh"
  SHDEPS_RUST_CLI="$snapshot/shdeps"
  export DOT_TEST_SHDEPS_SNAPSHOT SHDEPS_LIB SHDEPS_RUST_CLI
}

_assert_contains() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$actual" == *"$expected"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected to contain '$expected', got '$actual')"
  fi
}

# Passes when ACTUAL holds either spelling of one fact. Dot and the dotfiles
# float to their latest releases independently, so a test that reads dot's
# report text must stay green on the dot before and after a rewording.
_assert_contains_either() {
  local desc="$1" older="$2" newer="$3" actual="$4"
  if [[ "$actual" == *"$newer"* ]]; then
    _pass "$desc"
  else
    _assert_contains "$desc" "$older" "$actual"
  fi
}

_assert_not_contains() {
  local desc="$1" unexpected="$2" actual="$3"
  if [[ "$actual" != *"$unexpected"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (should not contain '$unexpected')"
  fi
}

_assert_exit() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" -eq "$actual" ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected exit $expected, got $actual)"
  fi
}

_assert_file_exists() {
  local desc="$1" path="$2"
  if [[ -f "$path" ]]; then
    _pass "$desc"
  else
    _fail "$desc (file not found: $path)"
  fi
}

_assert_file_missing() {
  local desc="$1" path="$2"
  if [[ ! -f "$path" ]]; then
    _pass "$desc"
  else
    _fail "$desc (file should not exist: $path)"
  fi
}

_assert_file_content() {
  local desc="$1" expected="$2" path="$3"
  if [[ -f "$path" ]]; then
    local actual
    actual=$(cat "$path")
    if [[ "$actual" == "$expected" ]]; then
      _pass "$desc"
    else
      _fail "$desc (expected content '$expected', got '$actual')"
    fi
  else
    _fail "$desc (file not found: $path)"
  fi
}

# Take every permission from file $1. Fails, with the file readable again, where
# that does not stop this account from reading it: root ignores the mode.
_test_make_unreadable() {
  chmod 000 "$1" || return 1
  [[ -r "$1" ]] || return 0
  chmod 600 "$1"
  return 1
}

_test_files_equal() {
  local left_hash right_hash

  left_hash=$(git hash-object --no-filters -- "$1" 2>/dev/null) || return 1
  right_hash=$(git hash-object --no-filters -- "$2" 2>/dev/null) || return 1
  [[ "$left_hash" == "$right_hash" ]]
}

# ---------------------------------------------------------------------------
# Temp directory management
# ---------------------------------------------------------------------------

# Suites find their neighbors through BASH_SOURCE. One that was started by a
# relative path would look for them in the start directory below, so start it
# again by its absolute path, with the options that `bash -x` or `bash -e` set.
# Bash names no function while the suite itself loads this file.
if [[ "$0" == */* && "$0" != /* && -z "${FUNCNAME[*]-}" &&
  "${BASH_SOURCE[1]:-}" == "$0" && -f "$PWD/$0" ]]; then
  _dot_test_options=${-//[!ex]/}
  exec "$BASH" ${_dot_test_options:+"-$_dot_test_options"} "$PWD/$0" "$@"
fi

_DOT_TEST_TMP_ROOT=$(mktemp -d) || {
  echo "failed to create test temp root" >&2
  exit 1
}
if [[ -z "$_DOT_TEST_TMP_ROOT" || ! -d "$_DOT_TEST_TMP_ROOT" ]]; then
  echo "mktemp returned invalid test temp root: $_DOT_TEST_TMP_ROOT" >&2
  exit 1
fi
# Tools report physical paths, and on macOS both /tmp and /var are links into
# /private. Resolve the folder once, so that each suite can compare with it.
_DOT_TEST_TMP_ROOT=$(cd -P -- "$_DOT_TEST_TMP_ROOT" && pwd -P) || exit 1
CLEANUP_DIRS+=("$_DOT_TEST_TMP_ROOT")

# An empty fixture path (`cd "$repo"`, `git -C "$repo"`) means the current
# directory. Were that a checkout, a fixture's `git config` or `git worktree`
# would change it. So every suite starts in an empty directory that is no
# repository. Git searches neither the temporary root nor what is above it,
# where TMPDIR can lie inside a repository. A suite must name a checkout to
# reach it.
if ! mkdir "$_DOT_TEST_TMP_ROOT/start" || ! cd "$_DOT_TEST_TMP_ROOT/start"; then
  echo "failed to enter the test start directory" >&2
  exit 1
fi
unset OLDPWD
export GIT_CEILING_DIRECTORIES="$_DOT_TEST_TMP_ROOT:${_DOT_TEST_TMP_ROOT%/*}"
DOT_TEST_ENV_CLEAN+=("GIT_CEILING_DIRECTORIES=$GIT_CEILING_DIRECTORIES")

# clean-env.sh explains why no suite keeps the HOME of its caller. This gives it an
# empty one, unless the suite has chosen its own before. A few suites do not
# start with that file, so do its part for them as well.
export DOT_TEST_SOURCE_HOME="${DOT_TEST_SOURCE_HOME:-${HOME:-}}"
export DOT_TEST_HOST_HOME="${DOT_TEST_HOST_HOME:-${HOME:-}}"
if [[ ${HOME:-} != /dev/null ]]; then
  for _dot_test_name in XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR; do
    _dot_test_tmp=${TMPDIR:-/tmp}
    [[ ${!_dot_test_name:-} == "${_dot_test_tmp%/}"/* ]] || unset "$_dot_test_name"
  done
  unset _dot_test_name _dot_test_tmp
fi
case ${HOME:-} in
  '' | /dev/null | "$DOT_TEST_SOURCE_HOME" | "$DOT_TEST_HOST_HOME")
    export HOME="$_DOT_TEST_TMP_ROOT/home"
    mkdir "$HOME" || exit 1
    ;;
esac
# A shorter name for the tree with the sources.
# shellcheck disable=SC2034 # read by the suites
REAL_HOME=$DOT_TEST_SOURCE_HOME

# The shell that sourced this file: the suite _dot_test_abort stops. Recorded
# here, not read from $$, so helpers sourced inside some script's subshell
# stop only that subshell's suite. Bash 3.2 has no BASHPID; there
# `sh -c 'echo $PPID'` names the sourcing shell.
_DOT_TEST_MAIN_PID=${BASHPID:-$(exec sh -c 'echo "$PPID"' 2>/dev/null)}
_DOT_TEST_MAIN_PID=${_DOT_TEST_MAIN_PID:-$$}

# Set REPLY to the parent pid of $1 and succeed only if it's all digits.
# /proc/<pid>/stat where it exists (Linux, Termux, WSL; read with builtins
# only), else `ps -o ppid=` (macOS). Field 4 follows the last ") ", since the
# command name may itself hold ")", spaces or a newline; `read -d ''` takes
# the whole file so a newline there can't cut the line short. The read is
# tried directly, with no -r test first: the group's 2>/dev/null also
# silences the redirect's own error, so a missing /proc or a pid that just
# exited falls through to `ps` quietly.
_dot_test_ppid() {
  local stat=
  REPLY=
  { IFS= read -r -d '' stat <"/proc/$1/stat"; } 2>/dev/null
  if [[ -n $stat ]]; then
    stat=${stat##*) }
    stat=${stat#* }
    REPLY=${stat%% *}
  else
    REPLY=$(ps -o ppid= -p "$1" 2>/dev/null)
    REPLY=${REPLY#"${REPLY%%[![:space:]]*}"}
    REPLY=${REPLY%"${REPLY##*[![:space:]]}"}
  fi
  [[ -n $REPLY && $REPLY != *[!0-9]* ]]
}

# Abort the whole suite: print the message, then exit. The temp helpers
# usually run in a command substitution, where `exit` only leaves the
# subshell, so a bare `x=$(_tmpdir)` caller would carry on with x empty and
# write into the cwd or /. From a subshell this also sends TERM to the suite
# (_DOT_TEST_MAIN_PID), whose EXIT trap still cleans up before it dies by
# SIGTERM (the runner sees 143), and then to every fork between this subshell
# and the suite: an enclosing `( ... )`, `y=$(f)` or `&` job would otherwise
# run on with the empty value after the suite is gone. The suite goes first so
# it can't resume when a fork it waits on dies. The walk is bounded (64 hops,
# pid 1, an unreadable parent) and the forks are signalled only when it
# reaches the suite, so a reparented chain never reaches an unrelated process;
# otherwise only the suite is signalled. SIGPIPE is ignored first so a stderr
# pipe whose reader is gone can't kill this shell before it signals; the
# message is lost, the abort isn't.
_dot_test_abort() {
  local self pid n=0 forks=() main=${_DOT_TEST_MAIN_PID:-$$}
  trap '' PIPE
  echo "$*" >&2
  self=${BASHPID:-$(exec sh -c 'echo "$PPID"' 2>/dev/null)}
  if [[ $self != "$main" ]]; then
    pid=$self
    while [[ -n $pid && $pid != "$main" && $pid != 1 ]] && ((n < 64)); do
      n=$((n + 1))
      _dot_test_ppid "$pid" || break
      pid=$REPLY
      [[ $pid == "$main" || $pid == 1 ]] || forks+=("$pid")
    done
    # Invariant: the suite is TERMed before any fork, and nothing forks
    # between the walk and these kills. A fork TERMed first (or mid-walk,
    # while `ps` runs) lets the suite reap it, run on and exit 0 before its
    # own TERM lands.
    kill -TERM "$main" 2>/dev/null
    if [[ $pid == "$main" && ${#forks[@]} -gt 0 ]]; then
      kill -TERM "${forks[@]}" 2>/dev/null
    fi
  fi
  exit 1
}

# _tmpdir, _tmpfile and _tmux_socket abort the suite on failure (see
# _dot_test_abort), including any forks between the failed call and the
# suite, so a bare `x=$(_tmpdir)` stops the suite instead of running on with
# an empty path. An existing `|| exit 1` is harmless.
_tmpdir() {
  local d
  d=$(mktemp -d "$_DOT_TEST_TMP_ROOT/tmp.XXXXXX") ||
    _dot_test_abort "failed to create test temp directory"
  if [[ -z "$d" || "$d" != "$_DOT_TEST_TMP_ROOT"/* || ! -d "$d" ]]; then
    _dot_test_abort "mktemp returned invalid test temp directory: $d"
  fi
  echo "$d"
}

_tmpfile() {
  local f
  f=$(mktemp "$_DOT_TEST_TMP_ROOT/file.XXXXXX") ||
    _dot_test_abort "failed to create test temp file"
  if [[ -z "$f" || "$f" != "$_DOT_TEST_TMP_ROOT"/* || ! -f "$f" ]]; then
    _dot_test_abort "mktemp returned invalid test temp file: $f"
  fi
  echo "$f"
}

# Print the bash that a test may copy to start it under another name. On a Mac,
# Santa can allow Homebrew's bash only at its own path. It then refuses the
# copy, with a dialog on the user's screen. It knows Apple's bash by signature,
# wherever that is. support/copied_bash.py is the same for Python.
_test_bash_to_copy() {
  if [[ $OSTYPE == darwin* ]]; then
    echo /bin/bash
  else
    type -P bash
  fi
}

# Print a tmux socket path short enough for the ~107-byte Unix socket
# limit. The runner overrides TMPDIR with a deep per-suite root, so sockets
# live one level below the pre-override DOT_TEST_SYSTEM_TMPDIR instead.
# Callers run this in a command substitution, so registration cannot happen
# here: the caller must add "${socket%/*}" to CLEANUP_DIRS for EXIT-trap
# removal. A failure aborts the whole suite (_dot_test_abort) rather than
# letting an unchecked call cascade with an empty socket.
_tmux_socket() {
  local base=${DOT_TEST_SYSTEM_TMPDIR:-${TMPDIR:-/tmp}}
  local d socket
  d=$(mktemp -d "$base/dts.XXXXXX") ||
    _dot_test_abort "failed to create tmux socket directory"
  if [[ -z "$d" || ! -d "$d" ]]; then
    _dot_test_abort "mktemp returned invalid tmux socket directory: $d"
  fi
  socket=$d/tmux.sock
  if ((${#socket} > 100)); then
    _dot_test_abort "tmux socket path too long (${#socket} bytes): $socket"
  fi
  echo "$socket"
}

# Set TMUX_FIXTURE_ENV to an `env -i` prefix for a private tmux server that
# loads the real tmux config from CONFIG_HOME without the caller's live state.
# The server, its panes, and every run-shell or hook child inherit the
# environment the server starts with. Under the caller's HOME and SHELL,
# panes would source the live shell startup files, and config-time plugin
# managers, restore scripts, and `~/.local/bin` helpers would run against
# live state. The fixture HOME exposes only the tmux config, read-only.
_tmux_fixture_env() {
  local config_home=${1:?config home required} fixture passthrough

  fixture=$(_tmpdir) || return 1
  mkdir -p "$fixture/.config" || return 1
  ln -s "$config_home/.config/tmux" "$fixture/.config/tmux" || return 1
  # PYTHONDONTWRITEBYTECODE survives the clear for the PTY drivers, whose
  # support-module import would otherwise write __pycache__ into the tree.
  TMUX_FIXTURE_ENV=("${DOT_TEST_ENV_CLEAN[@]}" HOME="$fixture" PATH="$PATH"
    SHELL=/bin/sh TERM="${TERM:-xterm-256color}" TMPDIR="${TMPDIR:-/tmp}"
    PYTHONDONTWRITEBYTECODE=1)
  # tmux needs a UTF-8 locale, and Termux supplies its root through PREFIX.
  for passthrough in LANG LC_ALL LC_CTYPE PREFIX; do
    [[ -n ${!passthrough:-} ]] &&
      TMUX_FIXTURE_ENV+=("$passthrough=${!passthrough}")
  done
  return 0
}

# The supported tmux floor: the "# tmux minimum: MAJOR.MINOR" marker above
# tmux.conf's version guard, the one statement every test derives it from.
_tmux_floor() {
  local config=${DOT_TEST_SOURCE_HOME:-$HOME}/.config/tmux/tmux.conf
  sed -n 's/^# tmux minimum: \([0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' "$config"
}

# Print how VERSION (#{version} or tmux -V) reads: "MAJOR MINOR", or
# "newest" for master, openbsd-* and anything the rule cannot read. One
# leading next- is ignored and only the minor's leading digits count, so
# 3.3a, 3.3-rc and next-3.3 all read as 3 3.
_tmux_release() {
  local version=${1#tmux } major minor
  case $version in master | openbsd-*)
    echo newest
    return
    ;;
  esac
  version=${version#next-}
  major=${version%%.*}
  minor=${version#*.}
  minor=${minor%%[!0-9]*}
  if [[ $version == *.* && $major =~ ^[0-9]+$ && $minor =~ ^[0-9]+$ ]]; then
    echo "$((10#$major)) $((10#$minor))"
  else
    echo newest
  fi
}

# Whether VERSION is MAJOR.MINOR or newer; unreleased and unknown builds are.
_tmux_at_least() {
  local release want_major=${2%%.*} want_minor=${2#*.} major minor
  release=$(_tmux_release "$1")
  [[ $release == newest ]] && return 0
  read -r major minor <<<"$release"
  ((major > want_major || (major == want_major && minor >= want_minor)))
}

# Whether VERSION meets the floor.
_tmux_supported() {
  _tmux_at_least "$1" "$(_tmux_floor)"
}

# Settle whether this suite can use a real tmux: 0 when the tmux on PATH
# meets the floor. Otherwise LABEL's real-tmux coverage is reported skipped,
# or failed under DOT_TEST_REQUIRE_TMUX=1, and this returns 1. Shared CI
# names the floor it chose tmux for in CI_TMUX_FLOOR, which must match the
# marker, and under CI_TMUX_FLOOR_EXACT=1 tmux must be exactly that release.
_test_require_tmux() {
  local label=${1:?label required} floor reported reason=''
  floor=$(_tmux_floor)
  if [[ -z $floor ]]; then
    _fail "$label: tmux.conf states no '# tmux minimum:' floor"
    return 1
  fi
  if ! reported=$(tmux -V 2>/dev/null); then
    reported=''
    reason='tmux unavailable'
  elif ! _tmux_supported "$reported"; then
    reason="$reported is older than tmux $floor"
  fi
  if [[ -n ${CI_TMUX_FLOOR:-} ]]; then
    if [[ ${CI_TMUX_FLOOR%%[!0-9.]*} != "$floor" ]]; then
      _fail "$label: CI_TMUX_FLOOR=$CI_TMUX_FLOOR does not match the tmux.conf floor $floor"
      return 1
    fi
    if [[ ${CI_TMUX_FLOOR_EXACT:-0} == 1 && $reported != "tmux $CI_TMUX_FLOOR" ]]; then
      _fail "$label: CI_TMUX_FLOOR_EXACT=1 wants tmux $CI_TMUX_FLOOR, found ${reported:-no tmux}"
      return 1
    fi
  fi
  [[ -z $reason ]] && return 0
  if [[ ${DOT_TEST_REQUIRE_TMUX:-0} == 1 ]]; then
    _fail "$label: $reason, but DOT_TEST_REQUIRE_TMUX=1"
  else
    _pass "$label: $reason, real-tmux coverage skipped"
  fi
  return 1
}

_cleanup_dir() {
  local d="$1" retries=2

  # Git can leave a short-lived asynchronous helper writing under the fixture
  # HOME after the command returns. Give that writer a bounded chance to exit;
  # a persistent leak still fails loudly on the final attempt.
  while ((retries > 0)); do
    rm -rf "$d" 2>/dev/null
    [[ ! -e "$d" && ! -L "$d" ]] && return 0
    retries=$((retries - 1))
    sleep 0.05
  done

  rm -rf "$d"
  if [[ -e "$d" || -L "$d" ]]; then
    echo "test cleanup did not remove: $d" >&2
    return 1
  fi
}

_cleanup() {
  local d status=0
  for d in "${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}"; do
    _cleanup_dir "$d" || status=$?
  done
  return "$status"
}

_cleanup_on_exit() {
  local status="$1" cleanup_status=0

  trap - EXIT
  _cleanup || cleanup_status=$?
  if ((status == 0 && cleanup_status != 0)); then
    status=$cleanup_status
  fi
  exit "$status"
}
trap '_cleanup_on_exit "$?"' EXIT

# Git treats inherited repository and configuration selectors as higher
# priority than the fixture's working directory and local configuration.
unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_DIR GIT_GRAFT_FILE
unset GIT_INDEX_FILE GIT_NAMESPACE GIT_NO_REPLACE_OBJECTS GIT_OBJECT_DIRECTORY
unset GIT_PREFIX GIT_QUARANTINE_PATH GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE
unset GIT_TEMPLATE_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE
unset GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$_DOT_TEST_TMP_ROOT/gitconfig"

# ---------------------------------------------------------------------------
# Common test setup
# ---------------------------------------------------------------------------

# Create a mock HOME without the settings of the caller. Sets TEST_HOME and HOME.
_mock_home() {
  TEST_HOME=$(_tmpdir) || return 1
  export HOME="$TEST_HOME"
  # Clear caller-owned absolute roots so every tool uses its standard HOME
  # default. This also keeps nested fresh-HOME subprocesses isolated to their
  # own HOME instead of pinning them to the outer fixture's directories.
  unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME
  unset MISE_DATA_DIR MISE_CONFIG_DIR MISE_STATE_DIR MISE_CACHE_DIR
  unset SHDEPS_CONF_DIR SHDEPS_HOOKS_DIR SHDEPS_STATE_DIR
  unset SHDEPS_INSTALL_DIR SHDEPS_BIN_DIR SHDEPS_GIT_DEV_DIR
  unset SHDEPS_DIR SHDEPS_BIN SHDEPS_LIB SHDEPS_LUA_DIR
  # The same goes for tool-specific overrides a live login exports: each
  # outranks the HOME default, so without this a fixture would still read or
  # write the caller's Hive Memory config, AgentGuard and Sley protected-repo
  # policy, agent session stores, gh credentials, shell history, search or
  # startup config, and (through TMUX) the caller's live tmux server.
  local name
  for name in $(compgen -e); do
    case $name in
      AGENTGUARD_*) unset "$name" ;;
    esac
  done
  unset HIVE_MEMORY_CONFIG SLEY_BARE_REPO_GIT_DIR SLEY_BARE_REPO_WORK_TREE
  unset CODEX_HOME CLAUDE_CONFIG_DIR CLAUDE_CODE_CURRENT_TRANSCRIPT_PATH
  unset PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR PI_SESSION_FILE
  unset GH_CONFIG_DIR RIPGREP_CONFIG_PATH LG_CONFIG_FILE ZDOTDIR HISTFILE
  unset TMUX TMUX_PANE
  # Isolate tests from real user and system Git config (e.g. core.fsmonitor or
  # commit signing can spawn external processes). Use an empty writable global
  # file so fixture `git config --global` calls still succeed.
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL="$TEST_HOME/.gitconfig-test"
  touch "$GIT_CONFIG_GLOBAL"
}

# Make every git call in the suite hermetic: no system config, a private
# global config, and an environment config list replacing any inherited
# GIT_CONFIG_COUNT entries or `git -c` parameters (which outrank both
# files). Signing stays off,
# so a developer's commit.gpgSign cannot fail fixture commits. Extra
# KEY VALUE pairs join the environment list.
_test_hermetic_git() {
  local i=0 key
  for key in $(compgen -e); do
    case $key in
      GIT_CONFIG_KEY_* | GIT_CONFIG_VALUE_*) unset "$key" ;;
    esac
  done
  # `git -c` settings inherited from a parent git process.
  unset GIT_CONFIG_PARAMETERS
  export GIT_CONFIG_NOSYSTEM=1
  GIT_CONFIG_GLOBAL=$(_tmpdir)/gitconfig || return 1
  export GIT_CONFIG_GLOBAL
  : >"$GIT_CONFIG_GLOBAL"
  set -- commit.gpgSign false tag.gpgSign false "$@"
  while (($# >= 2)); do
    export "GIT_CONFIG_KEY_$i=$1" "GIT_CONFIG_VALUE_$i=$2"
    i=$((i + 1))
    shift 2
  done
  export GIT_CONFIG_COUNT=$i
}

# Canonical git identity for test repos. Tests never assert on these values;
# they exist only so commits in fixtures have a valid author.
DOT_TEST_GIT_EMAIL="test@test.com"
DOT_TEST_GIT_NAME="Test"

# Set the test git identity on a repo. Pass the git invocation as arguments so
# any form works, e.g.:
#   _git_set_test_identity git -C "$dir"
#   _git_set_test_identity $GIT
#   _git_set_test_identity "${SOME_GIT_ARRAY[@]}"
_git_set_test_identity() {
  "$@" config user.email "$DOT_TEST_GIT_EMAIL"
  "$@" config user.name "$DOT_TEST_GIT_NAME"
}

# Create a temp bin directory for mock commands. Returns the path, or
# returns 1 if _tmpdir failed (which also aborts the suite).
# IMPORTANT: callers must also run `export PATH="$dir:$PATH"` since
# $() runs in a subshell and the export here won't affect the caller.
_mock_bin() {
  local d
  d=$(_tmpdir) || return 1
  echo "$d"
}

# ---------------------------------------------------------------------------
# Portable timeout wrapper backed by the repository-required Python 3 runtime.
# One supervisor keeps timeout, signal, and process-group behavior identical on
# Linux and macOS.
# ---------------------------------------------------------------------------

_DOT_TEST_TIMEOUT=${DOT_TEST_TIMEOUT:-}
if [[ -z $_DOT_TEST_TIMEOUT ]]; then
  _DOT_TEST_PROVIDER_ROOT=$(_test_dot_root 2>/dev/null || true)
  _DOT_TEST_TIMEOUT=${_DOT_TEST_PROVIDER_ROOT:+$_DOT_TEST_PROVIDER_ROOT/lib/dot/public/test-timeout-v1}
fi

_with_provider_timeout() {
  local secs="$1"
  shift
  "$_DOT_TEST_TIMEOUT" "$secs" "$@"
}

_with_timeout() {
  local secs="$1"
  shift
  if [[ -x $_DOT_TEST_TIMEOUT ]]; then
    _with_provider_timeout "$secs" "$@"
  else
    echo "test timeout requires the standalone Dot timeout helper" >&2
    return 127
  fi
}

# ---------------------------------------------------------------------------
# SSH config: Eternal Terminal compatibility
# ---------------------------------------------------------------------------

# Eternal Terminal 7.0 does not ask OpenSSH where a host lives. Its client
# reads the SSH config with its own libssh-derived parser and uses the result
# for its own connection to etserver: the destination's HostName directly, or
# the jump host's HostName on the jump port. Only the ssh it spawns to start
# the servers reads the config as OpenSSH does. The parser differs from
# OpenSSH in ways that silently split the two routes:
#
# - `Match` criteria are never evaluated: the rest of the line is re-read as
#   its own directive. `Match host X exec ...` reads as `Host X ...`, and
#   `Match user X` sets User; `Match all` and `Match exec ...` start no block,
#   so their options join the previous one.
# - `ProxyJump none` names a jump host called "none", so ET dials none:2022.
# - ProxyCommand never reaches ET's own connection.
# - A jump host is used only for its HostName and User. ET dials that name
#   directly and passes `-J user@<HostName>` to ssh, so a jump host's own
#   ProxyJump, ProxyCommand, or other settings under its alias are lost, and
#   a multi-hop `ProxyJump a,b` cannot work.
# - ET never canonicalizes: it dials the bare name OpenSSH would search
#   CanonicalDomains for.
# - ET always sends a command, which OpenSSH refuses beside a RemoteCommand.
#
# ET's command line can add a jump (`--jumphost`) but never remove one, so a
# config that ET reads must give it the route OpenSSH computes. These helpers
# emulate that parser and client (et-v7.0.0 src/terminal/ParseConfigFile.hpp
# and TerminalClientMain.cpp) for the settings that decide a route. They check
# one config file in isolation, as `ssh -G -F` does: ET also reads
# /etc/ssh/ssh_config afterwards, where a matching HostName overrides the
# user's, which is host-specific and outside what a suite can pin. Constructs
# the emulation does not model (Include, `%` tokens in HostName or User) fail
# loudly instead of passing. The Python lives here because overlay suites
# link only this file from base dotfiles.

# Print the literal host names a config declares, one per line and sorted:
# every `Host` pattern and `Match host` list entry, negations included without
# their `!`, wildcards skipped. Suites use it to prove each alias is tested.
_ssh_config_aliases() {
  _ssh_config_et aliases "$@"
}

# Succeed when ET would take the same route as `ssh -G -F CONFIG` for every
# HOST, and for every jump host those routes name. `ssh -G` runs in the
# caller's environment, so `Match exec` probes see the caller's PATH shims;
# ET's result never depends on them. Each disagreement goes to stderr.
_ssh_et_routes_agree() {
  _ssh_config_et agree "$@"
}

# Print ET's route for each HOST as tab-separated `host hostname user
# proxyjump` (an unset jump is empty).
_ssh_et_routes() {
  _ssh_config_et routes "$@"
}

_ssh_config_et() {
  python3 - "$@" <<'PY'
import os
import pwd
import re
import subprocess
import sys

# Settings ET's parser feeds its own connection.
ET_KEYS = ("hostname", "user", "proxyjump")
# ET's ssh names a jump host by its HostName, so every OpenSSH setting must be
# the same for that name as for the alias, except these: `host` is the name
# itself, ET passes the user in `-J`, and `ssh -G` expands the name (`%n`)
# into ControlPath.
JUMP_IGNORED = {"host", "user", "controlpath"}


class Unsupported(Exception):
    pass


def tokens(line):
    """Split a config line the way ET's ssh_config_get_token does."""
    words, i, n = [], 0, len(line)
    while True:
        while i < n and line[i] in " \t":
            i += 1
        if i >= n:
            return words
        if line[i] == '"':
            # A quoted block is one word; an unmatched quote runs to the end.
            end = line.find('"', i + 1)
            end = n if end < 0 else end
            words.append(line[i + 1:end])
            i = end + 1
        else:
            # A bare word ends at whitespace or "=", so `Key=value` splits.
            end = i
            while end < n and line[end] not in " \t=":
                end += 1
            words.append(line[i:end])
            i = end
        while i < n and line[i] in " \t":
            i += 1
        if i < n and line[i] == "=":
            i += 1


def glob_match(name, pattern):
    """ET's match_pattern: only `*` and `?` are special, unlike fnmatch."""
    regex = "".join(".*" if c == "*" else "." if c == "?" else re.escape(c) for c in pattern)
    return re.fullmatch(regex, name, re.S) is not None


def pattern_list(name, word):
    """ET's match_pattern_list: 1 match, 0 none, -1 a negation matched."""
    result = 0
    for pattern in word.lower().split(","):
        negated = pattern.startswith("!")
        if negated:
            pattern = pattern[1:]
        if pattern and glob_match(name, pattern):
            if negated:
                return -1
            result = 1
    return result


class Reader:
    """One parse_ssh_config_file pass for one destination alias."""

    def __init__(self, host):
        self.host = host.lower()
        self.parsing = True
        self.seen = set()
        self.route = {"hostname": host, "user": None, "proxyjump": None}

    def line(self, number, words):
        """Apply one tokenized line, as ssh_config_parse_line does."""
        if not words or words[0].startswith("#"):
            return
        key, args = words[0].lower(), words[1:]
        if key == "match":
            # The rest of the line is parsed as a fresh directive.
            self.line(number, args)
        elif key == "include":
            raise Unsupported(f"line {number}: Include is not emulated")
        elif key == "host":
            self.parsing = False
            for word in args:
                matched = pattern_list(self.host, word)
                if matched < 0:
                    self.parsing = False
                    break
                if matched > 0:
                    self.parsing = True
        elif self.parsing and key in ET_KEYS and key not in self.seen:
            # First value wins: ET skips an option once a matching block set it.
            self.seen.add(key)
            if not args:
                return
            if key in ("hostname", "user") and "%" in args[0]:
                raise Unsupported(f"line {number}: % tokens in {key} are not emulated")
            self.route[key] = args[0]


def read_lines(path):
    """Tokenize every line of a config file."""
    try:
        with open(path) as config_file:
            return [tokens(line.rstrip()) for line in config_file]
    except OSError as error:
        raise SystemExit(f"cannot read SSH config {path}: {error.strerror}")


def et_route(lines, host):
    """ET's HostName, User and ProxyJump for an alias, with ET's defaults."""
    reader = Reader(host)
    for number, words in enumerate(lines, 1):
        reader.line(number, words)
    route = reader.route
    if route["user"] is None:
        route["user"] = pwd.getpwuid(os.getuid()).pw_name
    return route


def ssh_settings(path, host, *overrides):
    """Every setting `ssh -G` prints for host, as key -> list of values."""
    command = ["ssh", "-G", "-F", path]
    for override in overrides:
        command += ["-o", override]
    command.append(host)
    proc = subprocess.run(command, capture_output=True, text=True)
    if proc.returncode != 0:
        raise SystemExit(f"ssh -G {host} failed: {proc.stderr.strip()}")
    settings = {}
    for output in proc.stdout.splitlines():
        key, _, value = output.partition(" ")
        if value != "none":
            settings.setdefault(key, []).append(value)
    return settings


def ssh_route(path, host):
    """OpenSSH's route before canonicalization, plus the domains it would
    search for the name, without any DNS lookup.

    The pass with canonicalization off gives the route and the configured
    domains. A name ending in "." is fully qualified: OpenSSH never searches
    domains for it, but resolves it at once whenever canonicalization is on,
    so it gets no second pass. Otherwise clearing CanonicalDomains stops the
    canonical pass while `ssh -G` still prints the configured mode, and
    allowing the local fallback keeps that empty search from failing; an
    address needs no lookup there and still sees `Match canonical` blocks.
    """
    configured = ssh_settings(path, host, "CanonicalizeHostname=no")
    name = first(configured, "hostname") or host
    if name.endswith("."):
        return configured
    settings = ssh_settings(path, host, "CanonicalDomains=none", "CanonicalizeFallbackLocal=yes")
    mode = first(settings, "canonicalizehostname")
    proxied = first(settings, "proxyjump") or first(settings, "proxycommand")
    searched = mode == "always" or (mode in ("true", "yes") and not proxied)
    domains = " ".join(configured.get("canonicaldomains", []))
    max_dots = int(first(configured, "canonicalizemaxdots") or "1")
    if searched and domains and not is_address(name) and name.count(".") <= max_dots:
        settings["canonical-search"] = [domains]
    return settings


def is_address(name):
    return re.fullmatch(r"[0-9.]+|\[?[0-9a-fA-F:.]*:[0-9a-fA-F:.]*\]?", name) is not None


def first(settings, key):
    values = settings.get(key)
    return values[0] if values else None


def parse_hop(value):
    """Split a jump `[user@]host[:port]` into its parts, brackets removed."""
    user, _, hostport = value.rpartition("@")
    if hostport.startswith("["):
        host, _, rest = hostport[1:].partition("]")
        port = rest[1:] if rest.startswith(":") else ""
    elif hostport.count(":") == 1:
        host, _, port = hostport.partition(":")
    else:
        host, port = hostport, ""
    return user, host, port


def describe(value):
    return value if value else "(unset)"


class Checker:
    """Compare ET's and OpenSSH's routes, reporting each disagreement."""

    def __init__(self, path):
        self.path = path
        self.lines = read_lines(path)
        self.failed = False

    def report(self, message):
        self.failed = True
        print(message, file=sys.stderr)

    def destination(self, host):
        """Check `et host`; return the jump alias ET dials, if any."""
        et = et_route(self.lines, host)
        ssh = ssh_route(self.path, host)
        if first(ssh, "canonical-search"):
            self.report(f"ET route for {host}: OpenSSH searches CanonicalDomains "
                        f"{first(ssh, 'canonical-search')} for "
                        f"{first(ssh, 'hostname')}, but ET dials the bare name")
        if first(ssh, "remotecommand"):
            self.report(f"ET route for {host}: OpenSSH has RemoteCommand "
                        f"{first(ssh, 'remotecommand')}, which refuses ET's command")
        if et["hostname"].lower() != (first(ssh, "hostname") or "").lower():
            self.report(f"ET route for {host}: hostname et={et['hostname']} "
                        f"ssh={describe(first(ssh, 'hostname'))}")
        if et["user"] != first(ssh, "user"):
            self.report(f"ET route for {host}: user et={et['user']} "
                        f"ssh={describe(first(ssh, 'user'))}")
        if first(ssh, "proxycommand"):
            self.report(f"ET route for {host}: OpenSSH uses ProxyCommand "
                        f"{first(ssh, 'proxycommand')}, which ET's connection cannot follow")
        et_jump, ssh_jump = et["proxyjump"], first(ssh, "proxyjump")
        if et_jump == "none":
            self.report(f"ET route for {host}: proxyjump et=none ssh={describe(ssh_jump)} "
                        "(ET takes `none` as a host name)")
            return None
        if not et_jump and not ssh_jump:
            return None
        if not et_jump or not ssh_jump:
            self.report(f"ET route for {host}: proxyjump et={describe(et_jump)} "
                        f"ssh={describe(ssh_jump)}")
            return None
        if "," in et_jump or "://" in et_jump:
            self.report(f"ET route for {host}: ProxyJump {et_jump} is not a single "
                        "[user@]host[:port] hop, which is all ET 7.0 can use")
            return None
        if parse_hop(et_jump) != parse_hop(ssh_jump):
            self.report(f"ET route for {host}: proxyjump et={et_jump} ssh={ssh_jump}")
            return None
        return et_jump

    def jump(self, hop):
        """Check the jump host ET dials for a `ProxyJump hop` route."""
        user, alias, port = parse_hop(hop)
        target = et_route(self.lines, alias)["hostname"]
        by_alias = ssh_route(self.path, alias)
        if first(by_alias, "proxyjump") or first(by_alias, "proxycommand"):
            self.report(f"ET jump host {alias}: OpenSSH reaches it through "
                        f"{first(by_alias, 'proxyjump') or first(by_alias, 'proxycommand')}, "
                        "but ET dials a jump host directly and cannot chain")
        by_name = by_alias if target.lower() == alias.lower() else ssh_route(self.path, target)
        if first(by_name, "remotecommand"):
            self.report(f"ET jump host {alias}: OpenSSH has RemoteCommand "
                        f"{first(by_name, 'remotecommand')} for {target}, which refuses "
                        "ET's command")
        ignored = JUMP_IGNORED | ({"port"} if port else set())
        for key in sorted((set(by_alias) | set(by_name)) - ignored):
            if by_alias.get(key) != by_name.get(key):
                self.report(f"ET jump host {alias}: ET's ssh names it {target}, where "
                            f"{key} is {describe(' '.join(by_name.get(key, [])))} "
                            f"instead of {describe(' '.join(by_alias.get(key, [])))}")


def agree(path, hosts):
    checker = Checker(path)
    queue, checked, jumps = list(hosts), set(), set()
    try:
        while queue:
            host = queue.pop(0)
            if host in checked:
                continue
            checked.add(host)
            hop = checker.destination(host)
            if hop and hop not in jumps:
                jumps.add(hop)
                checker.jump(hop)
                # `et <jump host>` must work on its own as well.
                queue.append(parse_hop(hop)[1])
    except Unsupported as error:
        raise SystemExit(f"{path}: {error}")
    return 1 if checker.failed else 0


def aliases(path):
    names = set()
    for words in read_lines(path):
        if not words:
            continue
        key = words[0].lower()
        if key == "host":
            lists = words[1:]
        elif key == "match" and len(words) > 2 and words[1].lower() == "host":
            lists = [words[2]]
        else:
            continue
        for word in lists:
            for name in word.split(","):
                name = name[1:] if name.startswith("!") else name
                if name and not any(char in name for char in "*?"):
                    names.add(name)
    for name in sorted(names):
        print(name)
    return 0


def main(argv):
    usage = "usage: _ssh_config_et {aliases CONFIG | agree CONFIG HOST... | routes CONFIG HOST...}"
    if len(argv) < 2 or argv[0] not in ("aliases", "agree", "routes"):
        raise SystemExit(usage)
    mode, path, hosts = argv[0], argv[1], argv[2:]
    if (mode == "aliases") != (not hosts):
        raise SystemExit(usage)
    if mode == "aliases":
        return aliases(path)
    if mode == "agree":
        return agree(path, hosts)
    lines = read_lines(path)
    for host in hosts:
        try:
            route = et_route(lines, host)
        except Unsupported as error:
            raise SystemExit(f"{path}: {error}")
        print("\t".join([host] + [route[key] or "" for key in ET_KEYS]))
    return 0


sys.exit(main(sys.argv[1:]))
PY
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

_test_skip_suite() {
  local reason=$1
  echo "SKIP: $reason"
  if [[ -n ${DOT_TEST_REPORTER:-} ]]; then
    "$DOT_TEST_REPORTER" skip "$reason" || exit 1
  fi
  exit 0
}

_test_summary() {
  echo ""
  if $_DOT_TEST_PRETTY; then
    local summary_color=green
    [[ $FAIL -ne 0 ]] && summary_color=red
    _test_style "$summary_color" "────────────────────────────────"
    if [[ $FAIL -eq 0 ]]; then
      _test_style green "✓ Results: $PASS passed, $FAIL failed"
    else
      _test_style red "✗ Results: $PASS passed, $FAIL failed"
    fi
    _test_style "$summary_color" "────────────────────────────────"
  else
    echo "================================"
    echo "Results: $PASS passed, $FAIL failed"
    echo "================================"
  fi
  if [[ -n ${DOT_TEST_REPORTER:-} ]]; then
    "$DOT_TEST_REPORTER" complete "$PASS" "$FAIL" || exit 1
  fi
  [[ $FAIL -eq 0 ]] && exit 0 || exit 1
}
