# shellcheck shell=bash
# merges.sh - merge hook coverage.

# Print the basenames of the base repository's tracked top-level hooks.
_dot_test_merge_hook_files() {
  local source_home="$1" tracked_hooks tracked_path
  local -a git_args=()

  if [[ -e "$source_home/.git" || -L "$source_home/.git" ]]; then
    git_args=(
      -c "safe.directory=$source_home"
      -C "$source_home"
    )
  elif [[ -d "$source_home/.dotfiles" ]]; then
    git_args=(
      -C "$source_home"
      "--git-dir=$source_home/.dotfiles"
      "--work-tree=$source_home"
    )
  else
    printf 'merge hook test: cannot resolve base repository for %s\n' \
      "$source_home" >&2
    return 1
  fi

  tracked_hooks=$(git "${git_args[@]}" ls-files -- \
    ':(glob).local/lib/dotfiles/merge-hooks.d/*.sh') || return 1
  while IFS= read -r tracked_path; do
    [[ -n "$tracked_path" ]] || continue
    printf '%s\n' "${tracked_path##*/}"
  done <<<"$tracked_hooks" | LC_ALL=C sort
}

# Print the identities of the base repository's tracked top-level hooks.
_dot_test_merge_hook_names() {
  local tracked_hooks hook_name
  tracked_hooks=$(_dot_test_merge_hook_files "$1") || return 1
  while IFS= read -r hook_name; do
    [[ -n "$hook_name" ]] || continue
    hook_name="${hook_name%.sh}"
    hook_name="${hook_name%.serial}"
    printf '%s\n' "$hook_name"
  done <<<"$tracked_hooks" | LC_ALL=C sort
}

dot_core_test_merges() {
  echo ""
  echo "=== Tool presence capability ==="

  REPLY=
  account_home_status=0
  _dot_account_home || account_home_status=$?
  account_scope_home=$REPLY
  _assert_eq "account scope: account HOME resolves" \
    "0" "$account_home_status"

  # dscl output parsing, using the shapes macOS really prints. Root's
  # two-value line is the case that once made every account-scoped hook
  # (including the cron merge) skip silently for root on macOS.
  _dot_dscl_home "NFSHomeDirectory: /Users/chris"
  _assert_eq "account scope: dscl single home" "/Users/chris" "$REPLY"
  _dot_dscl_home "NFSHomeDirectory: /var/root /private/var/root"
  _assert_eq "account scope: dscl takes the first of several homes" \
    "/var/root" "$REPLY"
  _dot_dscl_home $'NFSHomeDirectory:\n /Users/with space'
  _assert_eq "account scope: dscl home containing a space" \
    "/Users/with space" "$REPLY"
  _dot_dscl_home $'NFSHomeDirectory:\n /Users/with space\n /private/Users/with space'
  _assert_eq "account scope: dscl first of several spaced homes" \
    "/Users/with space" "$REPLY"
  dscl_status=0
  _dot_dscl_home "No such key: NFSHomeDirectory" || dscl_status=$?
  _assert_eq "account scope: dscl without the attribute fails" \
    "1|" "$dscl_status|$REPLY"
  dscl_status=0
  _dot_dscl_home "NFSHomeDirectory:" || dscl_status=$?
  _assert_eq "account scope: dscl attribute without a value fails" \
    "1|" "$dscl_status|$REPLY"
  dscl_status=0
  _dot_dscl_home "" || dscl_status=$?
  _assert_eq "account scope: empty dscl output fails" "1|" "$dscl_status|$REPLY"

  termux_account_status=0
  termux_account_home=$(dot_fixture_termux_account_home \
    "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/lib/compat.sh" \
    _dot_account_home) || termux_account_status=$?
  if [[ "$termux_account_status" -eq 77 ]]; then
    echo "  - skipping Termux account HOME check (mount namespace unavailable)"
  else
    _assert_eq "account scope: Termux account HOME resolves" \
      "0" "$termux_account_status"
    _assert_eq "account scope: Termux uses the fixed application HOME" \
      "/data/data/com.termux/files/home" "$termux_account_home"
  fi

  account_scope_status=0
  account_scope_command=$(
    env BASH_ENV='' HOME="$account_scope_home" DOT_TEST=0 \
      bash -s -- "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/lib/compat.sh" <<'BASH'
dot_hook_source() { return 0; }
dot_hook_warn() { :; }
. "$1" || exit
_dot_account_scoped_command "account scope test" id "" || exit
printf '%s' "$REPLY"
BASH
  ) || account_scope_status=$?
  _assert_eq "account scope: actual account HOME is accepted" \
    "0" "$account_scope_status"
  if [[ -n "$account_scope_command" && -x "$account_scope_command" ]]; then
    _pass "account scope: production command resolves from PATH"
  else
    _fail "account scope: production command resolves from PATH"
  fi

  account_spoof_home=$(_tmpdir)
  account_spoof_bin=$(_tmpdir)
  cat >"$account_spoof_bin/getent" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == "passwd" && -n "${2:-}" ]] || exit 1
printf '%s:x:1:1::%s:/bin/sh\n' "$2" "$ACCOUNT_SPOOF_HOME"
SH
  chmod +x "$account_spoof_bin/getent"

  account_hash_spoof_status=0
  env BASH_ENV='' HOME="$account_spoof_home" DOT_TEST=0 \
    PATH="$account_spoof_bin:$PATH" \
    ACCOUNT_SPOOF_GETENT="$account_spoof_bin/getent" \
    ACCOUNT_SPOOF_HOME="$account_spoof_home" \
    bash -s -- "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/lib/compat.sh" <<'BASH' || account_hash_spoof_status=$?
hash -p "$ACCOUNT_SPOOF_GETENT" getent
dot_hook_source() { return 0; }
dot_hook_warn() { :; }
. "$1" || exit
if _dot_account_scoped_command "account scope spoof" id ""; then
  exit 1
fi
BASH
  _assert_eq "account scope: command hash cannot authorize a synthetic HOME" \
    "0" "$account_hash_spoof_status"

  account_command_spoof_status=0
  env BASH_ENV='' HOME="$account_spoof_home" DOT_TEST=0 \
    PATH="$account_spoof_bin:$PATH" \
    ACCOUNT_SPOOF_GETENT="$account_spoof_bin/getent" \
    ACCOUNT_SPOOF_HOME="$account_spoof_home" \
    bash -s -- "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/lib/compat.sh" <<'BASH' || account_command_spoof_status=$?
# shellcheck disable=SC2329 # Invoked by the account resolver under test.
command() {
  if [[ "${1:-}" == "-p" && "${2:-}" == "getent" ]]; then
    shift 2
    "$ACCOUNT_SPOOF_GETENT" "$@"
    return
  fi
  builtin command "$@"
}
dot_hook_source() { return 0; }
dot_hook_warn() { :; }
. "$1" || exit
if _dot_account_scoped_command "account scope spoof" id ""; then
  exit 1
fi
BASH
  _assert_eq "account scope: command function cannot authorize a synthetic HOME" \
    "0" "$account_command_spoof_status"

  compare_left=$(_tmpfile)
  compare_same=$(_tmpfile)
  compare_different=$(_tmpfile)
  printf 'same\n' >"$compare_left"
  printf 'same\n' >"$compare_same"
  printf 'different\n' >"$compare_different"
  compare_status=0
  dot_config_files_equal "$compare_left" "$compare_same" || compare_status=$?
  _assert_eq "config comparison: identical files match without diffutils" \
    "0" "$compare_status"
  compare_status=0
  dot_config_files_equal "$compare_left" "$compare_different" || compare_status=$?
  _assert_eq "config comparison: different files do not match" \
    "1" "$compare_status"
  compare_status=0
  dot_config_files_equal "$compare_left" "$compare_left.missing" || compare_status=$?
  _assert_eq "config comparison: missing right file does not match" \
    "1" "$compare_status"
  compare_status=0
  dot_config_files_equal "$compare_left.missing" "$compare_left" || compare_status=$?
  _assert_eq "config comparison: missing left file does not match" \
    "1" "$compare_status"
  compare_status=0
  dot_config_files_equal "$compare_left.missing" "$compare_different.missing" || compare_status=$?
  _assert_eq "config comparison: missing files do not match" \
    "1" "$compare_status"

  # Fast path: with cmp on PATH the comparison answers without spawning
  # git at all. The shim records any fallback invocation. Minimal images
  # (Arch, CentOS Stream) ship no diffutils; there the git-fallback test
  # below covers the cmp-less behavior instead.
  if command -v cmp >/dev/null 2>&1; then
    compare_git_log=$(_tmpfile)
    compare_shim_bin=$(_tmpdir)
    cat >"$compare_shim_bin/git" <<SH
#!/usr/bin/env bash
printf 'git-spawned\n' >>"$compare_git_log"
exit 1
SH
    chmod +x "$compare_shim_bin/git"
    compare_saved_path=$PATH
    PATH="$compare_shim_bin:$PATH"
    dot_config_files_equal "$compare_left" "$compare_same"
    compare_fast_same=$?
    dot_config_files_equal "$compare_left" "$compare_different"
    compare_fast_different=$?
    dot_config_files_equal "$compare_left" "$compare_left.missing"
    compare_fast_missing=$?
    PATH=$compare_saved_path
    _assert_eq "config comparison: cmp path keeps verdicts" \
      "same=0 different=1 missing=1" \
      "same=$compare_fast_same different=$compare_fast_different missing=$compare_fast_missing"
    _assert_eq "config comparison: cmp path never spawns git" \
      "" "$(cat "$compare_git_log")"
  else
    echo "  - skipping cmp fast-path checks (cmp unavailable)"
  fi

  # Fallback path: without cmp the git comparison keeps identical verdicts.
  compare_nocmp_bin=$(_tmpdir)
  ln -s "$(command -v git)" "$compare_nocmp_bin/git"
  compare_saved_path=$PATH
  PATH="$compare_nocmp_bin"
  dot_config_files_equal "$compare_left" "$compare_same"
  compare_fallback_same=$?
  dot_config_files_equal "$compare_left" "$compare_different"
  compare_fallback_different=$?
  dot_config_files_equal "$compare_left" "$compare_left.missing"
  compare_fallback_missing=$?
  PATH=$compare_saved_path
  _assert_eq "config comparison: git fallback keeps verdicts" \
    "same=0 different=1 missing=1" \
    "same=$compare_fallback_same different=$compare_fallback_different missing=$compare_fallback_missing"

  # Leading-dash spellings compare by content on both paths.
  compare_dash_dir=$(_tmpdir)
  printf 'dash\n' >"$compare_dash_dir/-same-a"
  printf 'dash\n' >"$compare_dash_dir/-same-b"
  printf 'other\n' >"$compare_dash_dir/-other"
  compare_dash_verdicts=$(
    cd "$compare_dash_dir" || exit 3
    dot_config_files_equal "-same-a" "-same-b"
    printf 'same=%s\n' "$?"
    dot_config_files_equal "-same-a" "-other"
    printf 'different=%s\n' "$?"
  )
  _assert_eq "config comparison: leading-dash names compare by content" \
    "$(printf 'same=0\ndifferent=1')" "$compare_dash_verdicts"

  local tool_platform_impl tool_command_impl tool_path_impl
  tool_platform_impl=$(declare -f _dot_tool_platform)
  tool_command_impl=$(declare -f _dot_tool_command_present)
  tool_path_impl=$(declare -f _dot_tool_path_exists)

  _tool_presence_platform=Linux
  _tool_presence_commands=""
  _tool_presence_paths=""

  # shellcheck disable=SC2329 # Invoked by the capability helper under test.
  _dot_tool_platform() {
    printf '%s\n' "$_tool_presence_platform"
  }
  # shellcheck disable=SC2329 # Invoked by the capability helper under test.
  _dot_tool_command_present() {
    case ":$_tool_presence_commands:" in
      *":$1:"*) return 0 ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked by the capability helper under test.
  _dot_tool_path_exists() {
    case ":$_tool_presence_paths:" in
      *":$1:"*) return 0 ;;
      *) return 1 ;;
    esac
  }

  while IFS=: read -r logical_tool native_command; do
    _tool_presence_commands="$native_command"
    _assert_exit "tool presence: $logical_tool resolves $native_command" 0 \
      "$(
        _dot_tool_present "$logical_tool"
        printf '%s' "$?"
      )"
  done <<'TOOL_COMMANDS'
agent-rules:agent-rules-sync
cron:crontab
ssh:ssh
sshd:sshd
tmux:tmux
TOOL_COMMANDS

  _tool_presence_commands=fdfind
  _assert_exit "tool presence: shared ignore policy accepts Debian fd" 0 \
    "$(
      _dot_tool_present ignore
      printf '%s' "$?"
    )"

  _tool_presence_commands=""
  _assert_exit "tool presence: absent command-backed tool is rejected" 1 \
    "$(
      _dot_tool_present ssh
      printf '%s' "$?"
    )"

  _tool_presence_platform=Darwin
  _tool_presence_paths="$HOME/Applications/iTerm.app"
  _assert_exit "tool presence: macOS user app bundle enables iTerm2" 0 \
    "$(
      _dot_tool_present iterm2
      printf '%s' "$?"
    )"

  _tool_presence_paths="/Applications/Karabiner-Elements.app"
  _assert_exit "tool presence: macOS app bundle enables Karabiner" 0 \
    "$(
      _dot_tool_present karabiner
      printf '%s' "$?"
    )"

  _tool_presence_platform=WSL
  _tool_presence_commands=wezterm.exe
  _tool_presence_paths=""
  _assert_exit "tool presence: WSL accepts the Windows WezTerm command" 0 \
    "$(
      _dot_tool_present wezterm
      printf '%s' "$?"
    )"

  # The pinned Windows build deploys under %LOCALAPPDATA%, off PATH; the
  # deployment itself counts as presence so config sync survives removal
  # of any older install.
  _tool_presence_commands=""
  export DOT_TEST_WINDOWS_HOME=/fixture/winhome
  _tool_presence_paths="/fixture/winhome/AppData/Local/Programs/WezTerm/current/wezterm.exe"
  _assert_exit "tool presence: WSL accepts the deployed Windows WezTerm" 0 \
    "$(
      _dot_tool_present wezterm
      printf '%s' "$?"
    )"
  _tool_presence_paths=""
  _assert_exit "tool presence: WSL without WezTerm is rejected" 1 \
    "$(
      _dot_tool_present wezterm
      printf '%s' "$?"
    )"
  unset DOT_TEST_WINDOWS_HOME

  _tool_presence_platform=Linux
  _tool_presence_commands=""
  _tool_presence_paths="$HOME/.zshrc"
  _assert_exit "tool presence: grok-rc follows the loaders, not Grok" 0 \
    "$(
      _dot_tool_present grok-rc
      printf '%s' "$?"
    )"

  _tool_presence_paths=""
  _assert_exit "tool presence: unknown logical tools fail closed" 1 \
    "$(
      _dot_tool_present not-a-tool
      printf '%s' "$?"
    )"

  eval "$tool_platform_impl"
  eval "$tool_command_impl"
  eval "$tool_path_impl"

  echo "=== WezTerm Windows config backups ==="

  wezterm_bak_result=$(
    # shellcheck disable=SC2329 # Invoked by the hook under test.
    dot_hook_source() { return 0; }
    # shellcheck disable=SC2329 # Invoked by the hook under test.
    dot_config_files_equal() { [[ $(cat "$1") == "$(cat "$2")" ]]; }
    # shellcheck disable=SC2329 # Invoked by the hook under test.
    dot_sibling_tmp_for() { REPLY=$(mktemp "$(dirname "$1")/.tmp.XXXXXXXX"); }
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/wezterm.sh"
    bak_dir=$(_tmpdir)
    printf 'current\n' >"$bak_dir/src.lua"
    printf 'current\n' >"$bak_dir/.wezterm.lua"
    for stamp in 20260101000001 20260101000002 20260101000003 20260101000004 \
      20260101000005 20260101000006 20260101000007 20260101000008; do
      printf 'old %s\n' "$stamp" >"$bak_dir/.wezterm.lua.bak.$stamp"
    done
    printf 'keep\n' >"$bak_dir/.wezterm.lua.bak.not-a-timestamp"
    printf 'keep\n' >"$bak_dir/other.lua.bak.20260101000001"
    # A no-op copy still drains the backlog to the newest five.
    _wezterm_copy "$bak_dir/src.lua" "$bak_dir/.wezterm.lua" || exit 1
    bak_files=("$bak_dir"/.wezterm.lua.bak.[0-9]*)
    printf 'noop:%s\n' "${#bak_files[@]}"
    printf 'oldest-kept:%s\n' "$(printf '%s\n' "${bak_files[@]}" | LC_ALL=C sort | head -1)"
    # A changed copy takes a backup and stays at the cap.
    printf 'changed\n' >"$bak_dir/src.lua"
    _wezterm_copy "$bak_dir/src.lua" "$bak_dir/.wezterm.lua" || exit 1
    bak_files=("$bak_dir"/.wezterm.lua.bak.[0-9]*)
    printf 'changed:%s:%s\n' "${#bak_files[@]}" \
      "$(cat "$bak_dir/.wezterm.lua")"
    printf 'unrelated:%s:%s\n' \
      "$(cat "$bak_dir/.wezterm.lua.bak.not-a-timestamp")" \
      "$(cat "$bak_dir/other.lua.bak.20260101000001")"
  )
  _assert_contains "wezterm backups: no-op copy prunes to five" \
    "noop:5" "$wezterm_bak_result"
  _assert_contains "wezterm backups: newest five survive" \
    ".wezterm.lua.bak.20260101000004" "$wezterm_bak_result"
  _assert_contains "wezterm backups: changed copy stays at cap" \
    "changed:5:changed" "$wezterm_bak_result"
  _assert_contains "wezterm backups: unrelated files untouched" \
    "unrelated:keep:keep" "$wezterm_bak_result"

  echo "=== Merge hook tool gates ==="

  tool_gated_hooks=$(
    printf '%s\n' \
      agent-rules cron gh-token github-transport grok-rc ignore iterm2 karabiner ssh terminal tmux wezterm
  )
  # Root-gated hooks change system state, so the privilege check must precede
  # even the tool probe; ordinary user updates never touch them.
  root_gated_hooks=sshd
  # Herdr and Core only operate on platforms and accounts with a supported
  # build. Their focused suites own these separate platform gates.
  platform_gated_hooks=$'hc-restart\nhc-tui\nherdr'
  merge_hook_inventory_home=$(_tmpdir)
  mkdir -p "$merge_hook_inventory_home/.local/lib/dotfiles/merge-hooks.d/lib"
  printf '# tracked base hook\n' \
    >"$merge_hook_inventory_home/.local/lib/dotfiles/merge-hooks.d/git.sh"
  printf '# tracked support file, not a top-level hook\n' \
    >"$merge_hook_inventory_home/.local/lib/dotfiles/merge-hooks.d/lib/support.sh"
  printf '# untracked overlay hook\n' \
    >"$merge_hook_inventory_home/.local/lib/dotfiles/merge-hooks.d/overlay-extension.sh"
  git -C "$merge_hook_inventory_home" init -q
  git -C "$merge_hook_inventory_home" add \
    .local/lib/dotfiles/merge-hooks.d/git.sh \
    .local/lib/dotfiles/merge-hooks.d/lib/support.sh
  git -C "$merge_hook_inventory_home" \
    -c user.name='Dot Fixture' -c user.email=dot.fixture.invalid \
    -c commit.gpgsign=false commit -qm fixture
  _assert_eq "merge hook gates: conventional checkout inventories only base hooks" \
    "git" "$(_dot_test_merge_hook_names "$merge_hook_inventory_home")"
  _assert_eq "merge hook gates: checkout ownership mismatch inventories base hooks" \
    "git" "$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 \
      _dot_test_merge_hook_names "$merge_hook_inventory_home")"

  merge_hook_linked_parent=$(_tmpdir)
  merge_hook_linked_home="$merge_hook_linked_parent/home"
  git -C "$merge_hook_inventory_home" worktree add -q -b linked-layout \
    "$merge_hook_linked_home"
  printf '# untracked overlay hook\n' \
    >"$merge_hook_linked_home/.local/lib/dotfiles/merge-hooks.d/overlay-extension.sh"
  _assert_eq "merge hook gates: linked worktree inventories only base hooks" \
    "git" "$(_dot_test_merge_hook_names "$merge_hook_linked_home")"
  _assert_eq "merge hook gates: linked ownership mismatch inventories base hooks" \
    "git" "$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 \
      _dot_test_merge_hook_names "$merge_hook_linked_home")"

  merge_hook_dotfiles_home=$(_tmpdir)
  mkdir -p "$merge_hook_dotfiles_home/.local/lib/dotfiles/merge-hooks.d/lib"
  printf '# tracked base hook\n' \
    >"$merge_hook_dotfiles_home/.local/lib/dotfiles/merge-hooks.d/git.sh"
  printf '# tracked support file, not a top-level hook\n' \
    >"$merge_hook_dotfiles_home/.local/lib/dotfiles/merge-hooks.d/lib/support.sh"
  printf '# untracked overlay hook\n' \
    >"$merge_hook_dotfiles_home/.local/lib/dotfiles/merge-hooks.d/overlay-extension.sh"
  git init --bare -q "$merge_hook_dotfiles_home/.dotfiles"
  git -C "$merge_hook_dotfiles_home" \
    "--git-dir=$merge_hook_dotfiles_home/.dotfiles" \
    "--work-tree=$merge_hook_dotfiles_home" add \
    .local/lib/dotfiles/merge-hooks.d/git.sh \
    .local/lib/dotfiles/merge-hooks.d/lib/support.sh
  _assert_eq "merge hook gates: live dotfiles layout inventories only base hooks" \
    "git" "$(_dot_test_merge_hook_names "$merge_hook_dotfiles_home")"

  classified_hooks=$(_dot_test_merge_hook_names "$REAL_HOME")
  _assert_eq "merge hook gates: every base hook is classified" \
    "$(printf '%s\n%s\n%s\n' "$tool_gated_hooks" "$root_gated_hooks" "$platform_gated_hooks" | LC_ALL=C sort)" \
    "$classified_hooks"
  # Overlay and platform-gated hooks probe their own tools. An overlay
  # identity added back here would make base track that overlay's apps again.
  # `declare -f` prints
  # each case label on its own line; any label but the `*` default is taken
  # verbatim, so an alternation or quoted label cannot slip past the match.
  tool_table_names=$(
    declare -f _dot_tool_present |
      sed -n 's/^[[:space:]]*\([^[:space:]*][^[:space:]]*\))$/\1/p' | LC_ALL=C sort
  )
  _assert_eq "merge hook gates: the presence table names only tool and root gated hooks" \
    "$(printf '%s\n%s\n' "$tool_gated_hooks" "$root_gated_hooks" | LC_ALL=C sort)" "$tool_table_names"

  while IFS= read -r hook_name; do
    hook_path="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/$hook_name.sh"
    first_merge_statement=$(
      awk '
        /^merge\(\)[[:space:]]*\{/ { in_merge = 1; next }
        in_merge && /^[[:space:]]*$/ { next }
        in_merge && /^[[:space:]]*#/ { next }
        in_merge {
          sub(/^[[:space:]]+/, "")
          print
          exit
        }
      ' "$hook_path"
    )
    _assert_eq "$hook_name merge: tool guard is the first operation" \
      "_dot_tool_present $hook_name || return 0" "$first_merge_statement"

    absent_hook_output=$(
      (
        unset -f merge 2>/dev/null
        # shellcheck source=/dev/null
        . "$hook_path"
        # shellcheck disable=SC2329 # Invoked indirectly by the sourced hook.
        _dot_tool_present() { return 1; }
        merge
      ) 2>&1
    )
    absent_hook_status=$?
    _assert_exit "$hook_name merge: absent tool is a successful no-op" \
      0 "$absent_hook_status"
    _assert_eq "$hook_name merge: absent tool is silent" "" "$absent_hook_output"
  done <<<"$tool_gated_hooks"

  while IFS= read -r hook_name; do
    hook_path="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/$hook_name.sh"
    first_merge_statement=$(
      awk '
        /^merge\(\)[[:space:]]*\{/ { in_merge = 1; next }
        in_merge && /^[[:space:]]*$/ { next }
        in_merge && /^[[:space:]]*#/ { next }
        in_merge {
          sub(/^[[:space:]]+/, "")
          print
          exit
        }
      ' "$hook_path"
    )
    # shellcheck disable=SC2016 # Compare the literal source guard.
    _assert_eq "$hook_name merge: privilege guard is the first operation" \
      '_sshd_can_manage || return 0' \
      "$first_merge_statement"

    nonroot_hook_output=$(
      (
        unset -f merge 2>/dev/null
        # shellcheck source=/dev/null
        . "$hook_path"
        # shellcheck disable=SC2329 # Invoked indirectly by merge.
        _sshd_effective_uid() { printf '%s\n' 1000; }
        # shellcheck disable=SC2329 # Invoked indirectly by the privilege guard.
        _sshd_is_termux() { return 1; }
        # shellcheck disable=SC2329 # Must prove the root guard skips this.
        _dot_tool_present() {
          printf 'unexpected tool probe\n' >&2
          return 0
        }
        merge
      ) 2>&1
    )
    nonroot_hook_status=$?
    _assert_exit "$hook_name merge: non-root run is a successful no-op" \
      0 "$nonroot_hook_status"
    _assert_eq "$hook_name merge: non-root run is silent" \
      "" "$nonroot_hook_output"
  done <<<"$root_gated_hooks"

  echo "=== Merge hook support helpers ==="

  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d" "$TEST_HOME/.config/testapp"
  _assert_eq "merge hook support: source path uses active HOME" \
    "$TEST_HOME/.config/dot/merge-hooks.d/settings.json" \
    "$(_merge_hook_source settings.json)"
  # shellcheck disable=SC2016 # Exercise literal placeholders from config files.
  _assert_eq "merge hook support: expands leading \$HOME" \
    "$TEST_HOME/bin" \
    "$(_merge_hook_expand_home '$HOME/bin')"
  # shellcheck disable=SC2088 # Exercise literal tilde from config files.
  _assert_eq "merge hook support: expands leading tilde" \
    "$TEST_HOME/bin" \
    "$(_merge_hook_expand_home '~/bin')"
  # shellcheck disable=SC2016 # Exercise literal placeholders from config files.
  _assert_eq "merge hook support: expands \$HOME inside native config line" \
    "precommit.sley = $TEST_HOME/.local/share/cgraf78/sley/share/sley/hooks/sapling/sley-commit-gate" \
    "$(_merge_hook_expand_home 'precommit.sley = $HOME/.local/share/cgraf78/sley/share/sley/hooks/sapling/sley-commit-gate')"

  yq_resolver_home="$TEST_HOME/yq-resolver-home"
  yq_resolver_path="$TEST_HOME/yq-resolver-path"
  mkdir -p "$yq_resolver_home/.local/bin" "$yq_resolver_path"
  cat >"$yq_resolver_path/yq" <<'YQ'
#!/usr/bin/env bash
printf '%s\n' 'yq 3.4.3'
YQ
  cat >"$yq_resolver_home/.local/bin/yq" <<'YQ'
#!/usr/bin/env bash
printf '%s\n' 'yq (https://github.com/mikefarah/yq/) version v4.53.3'
YQ
  chmod +x "$yq_resolver_path/yq" "$yq_resolver_home/.local/bin/yq"
  _assert_eq "merge hook support: Shdeps yq survives an unrefreshed bootstrap PATH" \
    "$yq_resolver_home/.local/bin/yq" \
    "$(HOME="$yq_resolver_home" PATH="$yq_resolver_path:$DOT_TEST_SYSTEM_PATH" \
      _merge_hook_mikefarah_yq 2>/dev/null || true)"

  echo "=== tmux merge hook ==="

  tmux_home="$TEST_HOME/tmux-merge-home"
  tmux_bin="$tmux_home/bin"
  tmux_log="$tmux_home/tmux.log"
  tmux_server="$tmux_home/server-running"
  mkdir -p "$tmux_home/.config/tmux" "$tmux_bin"
  printf '%s\n' 'set -g status on' >"$tmux_home/.config/tmux/tmux.conf"
  cat >"$tmux_bin/tmux" <<'TMUX'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DOT_TEST_TMUX_LOG"
if [[ $1 == -N && $2 == -L && $3 == default ]]; then shift 3; fi
case "$1" in
  has-session)
    [[ -f "$DOT_TEST_TMUX_SERVER" ]] || exit 1
    if [[ ${2:-} == ';' && ${3:-} == display-message ]]; then
      cat "$DOT_TEST_TMUX_SERVER"
    fi
    ;;
  display-message) cat "$DOT_TEST_TMUX_SERVER" ;;
  source-file)
    if [[ -n ${DOT_TEST_TMUX_REPLACE_WITH:-} ]]; then
      printf '%s\n' "$DOT_TEST_TMUX_REPLACE_WITH" >"$DOT_TEST_TMUX_SERVER"
    fi
    ;;
  *) exit 2 ;;
esac
TMUX
  chmod +x "$tmux_bin/tmux"
  _run_tmux_merge_for_test() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/tmux.sh"
    merge
  }

  printf '%s\n' '/tmp/tmux-test/default:1234:1700000000' >"$tmux_server"
  : >"$tmux_log"
  tmux_missing_double_output=$(HOME="$tmux_home" PATH="$tmux_bin:$PATH" \
    DOT_TEST_TMUX_LOG="$tmux_log" DOT_TEST_TMUX_SERVER="$tmux_server" \
    _run_tmux_merge_for_test 2>&1)
  _assert_eq "tmux merge: test mode requires an explicit double" \
    "" "$(cat "$tmux_log")"
  _assert_contains "tmux merge: missing test double is reported" \
    "test tmux" "$tmux_missing_double_output"

  : >"$tmux_log"
  tmux_non_account_output=$(DOT_TEST=0 HOME="$tmux_home" \
    PATH="$tmux_bin:$PATH" DOT_TEST_TMUX_LOG="$tmux_log" \
    DOT_TEST_TMUX_SERVER="$tmux_server" _run_tmux_merge_for_test 2>&1)
  # The read-only probe is the only contact: no reload from a foreign HOME.
  _assert_eq "tmux merge: non-account HOME leaves the user server untouched" \
    "-N -L default has-session" "$(cat "$tmux_log")"
  _assert_contains "tmux merge: non-account HOME is reported" \
    "account home" "$tmux_non_account_output"

  # A disposable HOME with no running server has nothing to reload, so the
  # account guard has nothing to protect and must not warn.
  rm -f "$tmux_server"
  : >"$tmux_log"
  tmux_no_server_output=$(DOT_TEST=0 HOME="$tmux_home" \
    PATH="$tmux_bin:$PATH" DOT_TEST_TMUX_LOG="$tmux_log" \
    DOT_TEST_TMUX_SERVER="$tmux_server" _run_tmux_merge_for_test 2>&1)
  _assert_eq "tmux merge: non-account HOME without a server stays quiet" \
    "" "$tmux_no_server_output"
  _assert_eq "tmux merge: non-account HOME without a server only probes" \
    "-N -L default has-session" "$(cat "$tmux_log")"
  printf '%s\n' '/tmp/tmux-test/default:1234:1700000000' >"$tmux_server"

  tmux_probe='-N -L default has-session ; display-message -p #{socket_path}:#{pid}:#{start_time}'
  tmux_recheck='-N -L default display-message -p #{socket_path}:#{pid}:#{start_time}'
  : >"$tmux_log"
  TMUX='/tmp/tmux-test/named,2345,0' HOME="$tmux_home" PATH="$tmux_bin:$PATH" \
    DOT_TEST_TMUX="$tmux_bin/tmux" \
    DOT_TEST_TMUX_LOG="$tmux_log" \
    DOT_TEST_TMUX_SERVER="$tmux_server" _run_tmux_merge_for_test
  tmux_expected=$(printf '%s\n-N -L default source-file %s\n%s' \
    "$tmux_probe" "$tmux_home/.config/tmux/tmux.conf" "$tmux_recheck")
  _assert_eq "tmux merge: reloads the default server from a named session" \
    "$tmux_expected" "$(cat "$tmux_log")"

  # The caller can ask to leave running sessions alone: no contact at all, and
  # no stamp, so that the next ordinary update still reloads.
  : >"$tmux_log"
  rm -f "$tmux_home/.cache/dot/merge-tmux.stamp"
  tmux_kept_output=$(DOTFILES_KEEP_SESSIONS=1 HOME="$tmux_home" PATH="$tmux_bin:$PATH" \
    DOT_TEST_TMUX="$tmux_bin/tmux" DOT_TEST_TMUX_LOG="$tmux_log" \
    DOT_TEST_TMUX_SERVER="$tmux_server" _run_tmux_merge_for_test 2>&1)
  _assert_eq "tmux merge: kept sessions are not contacted" "" "$(cat "$tmux_log")"
  _assert_contains "tmux merge: kept sessions are reported" \
    "config not loaded into a running server" "$tmux_kept_output"
  _assert_file_missing "tmux merge: kept sessions leave no stamp" \
    "$tmux_home/.cache/dot/merge-tmux.stamp"

  rm -f "$tmux_server"
  : >"$tmux_log"
  HOME="$tmux_home" PATH="$tmux_bin:$PATH" DOT_TEST_TMUX="$tmux_bin/tmux" \
    DOT_TEST_TMUX_LOG="$tmux_log" \
    DOT_TEST_TMUX_SERVER="$tmux_server" _run_tmux_merge_for_test
  _assert_eq "tmux merge: skips reload when no server is running" \
    "$tmux_probe" "$(cat "$tmux_log")"

  # Run the hook with a limit of one second for every call.
  _run_tmux_merge_with_short_limit() {
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/tmux.sh"
    eval "$(declare -f _dot_bound | sed '1s/_dot_bound/_tmux_real_bound/')"
    # shellcheck disable=SC2329 # Called by the hook.
    _dot_bound() {
      shift
      _tmux_real_bound 1 "$@"
    }
    merge
  }
  # A server that does not answer must not hold the update up. Args: $1 = case,
  # $2 = DOT_TEST, which decides whether the hook probes first, $3 = tmux.
  _assert_tmux_stuck_server_fails() {
    local label="tmux merge: a server stuck at the $1" status=0 start=$SECONDS output
    output=$(HOME="$tmux_home" PATH="${3%/*}:$PATH" DOT_TEST="$2" DOT_TEST_TMUX="$3" \
      XDG_CACHE_HOME="$tmux_home/stuck-cache" TMUX_TMPDIR="$tmux_stuck_dir" \
      _run_tmux_merge_with_short_limit 2>&1) || status=$?
    if ((status != 0)); then
      _pass "$label fails the hook"
    else
      _fail "$label fails the hook"
    fi
    _assert_contains "$label is reported" "did not finish within" "$output"
    if ((SECONDS - start < 15)); then
      _pass "$label is not waited for"
    else
      _fail "$label is not waited for"
    fi
  }
  # A socket path has a short limit, so the directory cannot be below TEST_HOME.
  tmux_stuck_dir=$(mktemp -d /tmp/dot-tmux.XXXXXX 2>/dev/null) || tmux_stuck_dir=$(_tmpdir)
  CLEANUP_DIRS+=("$tmux_stuck_dir")
  tmux_real=$(PATH="${DOT_TEST_SYSTEM_PATH:-$PATH}:$PATH" type -P tmux) || tmux_real=''
  # A stopped server keeps the stdout that tmux passed to it. Only a real one
  # shows whether the hook then waits for a pipe although the client is gone.
  if [[ -n $tmux_real ]] &&
    env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$tmux_stuck_dir" \
      "$tmux_real" -f /dev/null -L default new-session -d 'sleep 120' 2>/dev/null &&
    tmux_stuck_pid=$(env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$tmux_stuck_dir" \
      "$tmux_real" -N -L default display-message -p '#{pid}') &&
    [[ $tmux_stuck_pid =~ ^[0-9]+$ ]]; then
    kill -STOP "$tmux_stuck_pid"
    # Release the server even if the hook hangs, so that a failure ends too.
    (
      sleep 40
      kill -KILL "$tmux_stuck_pid"
    ) >/dev/null 2>&1 &
    tmux_stuck_guard=$!
    _assert_tmux_stuck_server_fails probe 0 "$tmux_real"
    _assert_tmux_stuck_server_fails question 1 "$tmux_real"
    kill "$tmux_stuck_guard" 2>/dev/null
    wait "$tmux_stuck_guard" 2>/dev/null
    kill -KILL "$tmux_stuck_pid"
  else
    echo "  SKIP: stopped tmux server (tmux unavailable)"
  fi
  rm -rf "$tmux_stuck_dir"

  mkdir -p "$tmux_home/stuck-bin"
  cat >"$tmux_home/stuck-bin/tmux" <<TMUX
#!/usr/bin/env bash
[[ " \$* " != *" source-file "* ]] || sleep 30
exec "$tmux_bin/tmux" "\$@"
TMUX
  chmod +x "$tmux_home/stuck-bin/tmux"
  printf '%s\n' '/tmp/tmux-test/default:1234:1700000000' >"$tmux_server"
  DOT_TEST_TMUX_LOG="$tmux_log" DOT_TEST_TMUX_SERVER="$tmux_server" \
    _assert_tmux_stuck_server_fails reload 1 "$tmux_home/stuck-bin/tmux"
  printf '%s\n' '#!/bin/sh' 'exit 125' >"$tmux_home/failing-supervisor"
  chmod +x "$tmux_home/failing-supervisor"
  # Without a supervisor nothing was asked, which must not pass for "no server".
  tmux_unasked_status=0
  tmux_unasked_output=$(HOME="$tmux_home" PATH="$tmux_bin:$PATH" DOT_TEST_TMUX="$tmux_bin/tmux" \
    DOT_TEST_TMUX_LOG="$tmux_log" DOT_TEST_TMUX_SERVER="$tmux_server" \
    DOT_RUN_BOUNDED="$tmux_home/failing-supervisor" \
    _run_tmux_merge_for_test 2>&1) || tmux_unasked_status=$?
  _assert_exit "tmux merge: a failing supervisor fails the hook" 1 "$tmux_unasked_status"
  _assert_contains "tmux merge: a failing supervisor is reported" \
    "could not be asked" "$tmux_unasked_output"
  rm -f "$tmux_server"
  unset -f _assert_tmux_stuck_server_fails _run_tmux_merge_with_short_limit

  # Converged runs skip the reload: the stamp records the config plus
  # every conf.d include, and any change (content, mtime, include set,
  # corrupt stamp) reloads again.
  tmux_skip_home="$TEST_HOME/tmux-skip-home"
  tmux_skip_bin="$tmux_skip_home/bin"
  tmux_skip_log="$tmux_skip_home/tmux.log"
  tmux_skip_server="$tmux_skip_home/server-running"
  tmux_skip_cache="$tmux_skip_home/cache"
  mkdir -p "$tmux_skip_home/.config/tmux/conf.d" "$tmux_skip_bin" \
    "$tmux_skip_cache"
  printf '%s\n' 'set -g status on' \
    >"$tmux_skip_home/.config/tmux/tmux.conf"
  printf '%s\n' 'set -g mouse on' \
    >"$tmux_skip_home/.config/tmux/conf.d/10-base.conf"
  cp "$tmux_bin/tmux" "$tmux_skip_bin/tmux"
  printf '%s\n' '/tmp/tmux-test/default:1234:1700000000' >"$tmux_skip_server"
  tmux_skip_conf="$tmux_skip_home/.config/tmux/tmux.conf"
  tmux_skip_reload=$(printf '%s\n-N -L default source-file %s' \
    "$tmux_probe" "$tmux_skip_conf")
  tmux_skip_expected="$tmux_skip_reload"$'\n'"$tmux_recheck"
  tmux_saved_home=$HOME
  tmux_saved_path=$PATH
  if [[ -z ${XDG_CACHE_HOME+x} ]]; then
    tmux_xdg_unset=1
  else
    tmux_xdg_unset=0
    tmux_saved_xdg=$XDG_CACHE_HOME
  fi
  HOME=$tmux_skip_home
  PATH=$tmux_skip_bin:$PATH
  DOT_TEST_TMUX=$tmux_skip_bin/tmux
  DOT_TEST_TMUX_LOG=$tmux_skip_log
  DOT_TEST_TMUX_SERVER=$tmux_skip_server
  XDG_CACHE_HOME=$tmux_skip_cache
  export HOME PATH DOT_TEST_TMUX DOT_TEST_TMUX_LOG DOT_TEST_TMUX_SERVER
  export XDG_CACHE_HOME
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out1.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log1.txt"
  # Backdate explicitly (portable `-t`, not clock progression) so the
  # converged skip is deterministic even on 1s-mtime filesystems. The
  # fingerprint is content-based, so the backdate cannot fake a match.
  touch -t 202001010000 "$tmux_skip_conf" \
    "$tmux_skip_home/.config/tmux/conf.d/10-base.conf"
  tmux_skip_status=$?
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out2.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log2.txt"
  touch "$tmux_skip_conf"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out3.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log3.txt"
  printf '%s\n' 'set -g history-limit 5000' \
    >"$tmux_skip_home/.config/tmux/conf.d/20-extra.conf"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out4.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log4.txt"
  printf '%s\n' 'set -g mouse off' \
    >"$tmux_skip_home/.config/tmux/conf.d/10-base.conf"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out5.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log5.txt"
  printf '%s\n' 'garbage-not-a-stamp' \
    >"$tmux_skip_cache/dot/merge-tmux.stamp"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out6.txt" 2>&1
  cp "$tmux_skip_log" "$tmux_skip_home/log6.txt"
  touch -t 202001010000 "$tmux_skip_conf" "$tmux_skip_home/.config/tmux/conf.d/"*.conf
  printf '%s\n' '/tmp/tmux-test/default:2345:1700000001' >"$tmux_skip_server"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out-restart.txt" 2>&1
  _assert_eq "tmux merge: a replacement server reloads unchanged config" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_log")"
  tmux_stamp_before=$(cat "$tmux_skip_cache/dot/merge-tmux.stamp")
  printf '%s\n' '/tmp/tmux-test/default:3456:1700000002' >"$tmux_skip_server"
  : >"$tmux_skip_log"
  DOT_TEST_TMUX_REPLACE_WITH='/tmp/tmux-test/default:4567:1700000003' \
    _run_tmux_merge_for_test >"$tmux_skip_home/out-race.txt" 2>&1
  _assert_eq "tmux merge: reload checks the server again after sourcing" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_log")"
  _assert_eq "tmux merge: a server replaced during reload leaves the old stamp" \
    "$tmux_stamp_before" "$(cat "$tmux_skip_cache/dot/merge-tmux.stamp")"
  # Without cksum the fingerprint fails closed: the reload still runs
  # and succeeds, but no stamp is written. The restricted PATH hides
  # cksum while keeping the double plus every command the hook needs.
  tmux_nock_bin="$tmux_skip_home/nock-bin"
  mkdir -p "$tmux_nock_bin"
  # `stat` stays: the hook-source trust chain stats extension files, so
  # hiding it would break sourcing instead of the fingerprint.
  for tmux_tool in bash cat dirname mkdir mktemp mv rm stat; do
    ln -s "$(command -v "$tmux_tool")" "$tmux_nock_bin/$tmux_tool"
  done
  tmux_stamp_before=$(cat "$tmux_skip_cache/dot/merge-tmux.stamp")
  tmux_full_path=$PATH
  PATH="$tmux_skip_bin:$tmux_nock_bin"
  : >"$tmux_skip_log"
  _run_tmux_merge_for_test >"$tmux_skip_home/out7.txt" 2>&1
  tmux_nock_status=$?
  PATH=$tmux_full_path
  cp "$tmux_skip_log" "$tmux_skip_home/log7.txt"
  HOME=$tmux_saved_home
  PATH=$tmux_saved_path
  unset DOT_TEST_TMUX DOT_TEST_TMUX_LOG DOT_TEST_TMUX_SERVER
  if ((tmux_xdg_unset == 1)); then
    unset XDG_CACHE_HOME
  else
    XDG_CACHE_HOME=$tmux_saved_xdg
  fi
  export HOME PATH XDG_CACHE_HOME
  _assert_exit "tmux merge: first converged run exits 0" 0 \
    "$tmux_skip_status"
  _assert_eq "tmux merge: first run reloads and stamps" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_home/log1.txt")"
  _assert_contains "tmux merge: reload logs the hook line" \
    "tmux" "$(cat "$tmux_skip_home/out1.txt")"
  _assert_eq "tmux merge: converged run skips the reload" \
    "$tmux_probe" "$(cat "$tmux_skip_home/log2.txt")"
  _assert_eq "tmux merge: skipped run stays silent" \
    "" "$(cat "$tmux_skip_home/out2.txt")"
  _assert_eq "tmux merge: touched config reloads again" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_home/log3.txt")"
  _assert_eq "tmux merge: new include reloads again" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_home/log4.txt")"
  _assert_eq "tmux merge: changed include reloads again" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_home/log5.txt")"
  _assert_eq "tmux merge: corrupt stamp reloads again" \
    "$tmux_skip_expected" "$(cat "$tmux_skip_home/log6.txt")"
  _assert_exit "tmux merge: missing cksum still succeeds" 0 \
    "$tmux_nock_status"
  _assert_eq "tmux merge: missing cksum reloads again" \
    "$tmux_skip_reload" "$(cat "$tmux_skip_home/log7.txt")"
  _assert_eq "tmux merge: missing cksum writes no stamp" \
    "$tmux_stamp_before" "$(cat "$tmux_skip_cache/dot/merge-tmux.stamp")"

  if _test_require_tmux "tmux merge: private server test"; then
    (
      set -e
      tmux_real_base=$(_tmux_socket)
      export TMUX_TMPDIR=${tmux_real_base%/*}
      export HOME="$TMUX_TMPDIR/home" XDG_CACHE_HOME="$TMUX_TMPDIR/cache"
      export SHELL
      SHELL=$(command -v sh)
      unset TMUX TMUX_PANE
      export DOT_TEST=1 DOT_TEST_TMUX
      DOT_TEST_TMUX=$(command -v tmux)
      trap '
        tmux -N -L named kill-server >/dev/null 2>&1 || :
        tmux -N -L default kill-server >/dev/null 2>&1 || :
        _cleanup_dir "$TMUX_TMPDIR"
      ' EXIT
      mkdir -p "$HOME/.config/tmux"
      printf '%s\n' 'set-option -g @merge_probe loaded' >"$HOME/.config/tmux/tmux.conf"
      tmux -L named -f /dev/null new-session -d -s named 'exec cat'
      export TMUX
      TMUX=$(tmux -N -L named display-message -p '#{socket_path},#{pid},0')
      _run_tmux_merge_for_test
      test -z "$(tmux -N -L named show-options -gqv @merge_probe)"
      test ! -e "$XDG_CACHE_HOME/dot/merge-tmux.stamp"
      if tmux -N -L default has-session >/dev/null 2>&1; then exit 1; fi

      tmux -L default -f /dev/null new-session -d -s default 'exec cat'
      _run_tmux_merge_for_test
      test "$(tmux -N -L default show-options -gqv @merge_probe)" = loaded
      test -z "$(tmux -N -L named show-options -gqv @merge_probe)"
    )
    _assert_exit "tmux merge: a real named server cannot steal the default reload" 0 "$?"
  fi
  unset -f _run_tmux_merge_for_test merge 2>/dev/null

  echo "=== Karabiner source config ==="

  if command -v jq >/dev/null 2>&1; then
    karabiner_src="$REAL_HOME/.config/dot/merge-hooks.d/karabiner/profiles.d/10-windows-dotfiles.json"
    # Share the terminal conditions, except for apps using native paste
    # instead of WezTerm's own clipboard keymap.
    karabiner_terminal_mismatches=$(
      jq -c \
        --arg wezterm '^com\.github\.wez\.wezterm$' \
        --arg sheprd '^so\.pen\.herdr-gpui$' \
        --arg ovis '^sh\.ovis\.desktop$' '
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description != "V (Ctrl, Ctrl+Shift) [Only Sheprd and Ovis]")
          | .description as $rule
          | .manipulators[].conditions[]?
          | (.bundle_identifiers // []) as $bundles
          | ($sheprd, $ovis) as $app
          | ($bundles | map(select(. == $app)) | length) as $copies
          | (if ($bundles | index($wezterm)) == null then 0 else 1 end) as $expected
          | select($copies != $expected)
          | {rule: $rule, app: $app, condition: .type, expected: $expected, actual: $copies}
        ]
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Sheprd and Ovis match WezTerm outside native paste" \
      '[]' "$karabiner_terminal_mismatches"

    karabiner_native_paste=$(
      jq -c --arg sheprd '^so\.pen\.herdr-gpui$' --arg ovis '^sh\.ovis\.desktop$' '
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description == "V (Ctrl, Ctrl+Shift) [Only Sheprd and Ovis]")
          | if (.manipulators | length) == 2 and all(.manipulators[];
              .type == "basic" and .from.key_code == "v"
              and (.from.modifiers.optional // []) == []
              and .to == [{key_code: "v", modifiers: ["command"]}]
              and .conditions == [{type: "frontmost_application_if", bundle_identifiers: [$sheprd, $ovis]}])
            then .manipulators[].from.modifiers.mandatory
            else "invalid native paste rule" end
        ]
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: both native paste chords apply only in Sheprd and Ovis" \
      '[["control"],["control","shift"]]' "$karabiner_native_paste"

    karabiner_terminal_remaps=$(
      jq -c '
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[].manipulators[]
          | select(.from.key_code as $key | ["b", "c", "h", "j", "k", "l"] | index($key) != null)
          | select(((.from.modifiers.mandatory // []) - ["control"] | length) == 0
            and (((.from.modifiers.mandatory // []) | index("control")) != null
              or (((.from.modifiers.optional // []) | index("control")) != null)
              or (((.from.modifiers.optional // []) | index("any")) != null)))
          | ("so.pen.herdr-gpui", "sh.ovis.desktop") as $app
          | select(all(.conditions[]?;
              any(.bundle_identifiers[]?; . as $pattern | $app | test($pattern)) as $matches
              | if .type == "frontmost_application_if" then $matches
                elif .type == "frontmost_application_unless" then ($matches | not)
                else true end))
          | {app: $app, key: .from.key_code}
        ]
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Ctrl+B/C/H/J/K/L pass through in Sheprd and Ovis" \
      '[]' "$karabiner_terminal_remaps"

    karabiner_terminal_copy=$(
      jq -c --arg sheprd '^so\.pen\.herdr-gpui$' --arg ovis '^sh\.ovis\.desktop$' '
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[].manipulators[]
          | select(.from.key_code == "c" and .from.modifiers.mandatory == ["control", "shift"])
          | select(.to == [{key_code: "c", modifiers: ["command"]}])
          | ($sheprd, $ovis) as $app
          | select(any(.conditions[]; .type == "frontmost_application_if"
              and (.bundle_identifiers | index($app) != null)))
          | $app
        ] | sort
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Ctrl+Shift+C invokes native copy in Sheprd and Ovis" \
      '["^sh\\.ovis\\.desktop$","^so\\.pen\\.herdr-gpui$"]' "$karabiner_terminal_copy"

    # What a chord becomes in an app: Karabiner takes the first manipulator that
    # matches, so a new rule only works above the general one it is taken from.
    # Prints the result, or `raw` where no rule matches.
    _karabiner_chord() {
      jq -r --arg app "$1" --arg key "$2" --argjson mods "$3" '
        def applies:
          if .type == "frontmost_application_if"
          then any(.bundle_identifiers[]; . as $id | $app | test($id))
          elif .type == "frontmost_application_unless"
          then any(.bundle_identifiers[]; . as $id | $app | test($id)) | not
          else true end;
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[].manipulators[]
          | select(.from.key_code == $key)
          | (.from.modifiers.mandatory // []) as $need
          | (.from.modifiers.optional // []) as $may
          | select(($need - $mods) == [])
          | select(($may | index("any")) or ($mods - $need - $may) == [])
          | select(all(.conditions[]?; applies))
          | .to[0]
          | if has("shell_command") then "command"
            else ((.modifiers // []) + ($mods - $need) + [.key_code] | join("+")) end
        ][0] // "raw"
      ' "$karabiner_src"
    }

    # The general rules: Ctrl+Space is Cmd+Space, and Cmd with a number opens an
    # app from the Dock. Terminals, virtual machines and remote desktops keep both.
    while read -r karabiner_app karabiner_key karabiner_mods karabiner_want; do
      _assert_eq "karabiner: $karabiner_mods + $karabiner_key in $karabiner_app" \
        "$karabiner_want" "$(_karabiner_chord "$karabiner_app" "$karabiner_key" "$karabiner_mods")"
    done <<'CHORDS'
com.google.Chrome spacebar ["control"] command+spacebar
com.apple.finder spacebar ["control"] command+spacebar
com.microsoft.VSCode spacebar ["control","shift"] command+shift+spacebar
com.github.wez.wezterm spacebar ["control"] raw
com.apple.finder 3 ["command"] command
com.apple.finder 4 ["command","option"] command
com.apple.finder 5 ["command","control"] command
com.github.wez.wezterm 4 ["command"] raw
com.parallels.desktop.console 4 ["command"] raw
CHORDS

    # Editors in VS Code open suggestions with Ctrl+Space. The general rule
    # below it still serves every other app, and Ctrl+Shift+Space.
    while read -r karabiner_app karabiner_mods karabiner_want; do
      _assert_eq "karabiner: $karabiner_mods + space in $karabiner_app" \
        "$karabiner_want" "$(_karabiner_chord "$karabiner_app" spacebar "$karabiner_mods")"
    done <<'CHORDS'
com.facebook.fbvscode ["control"] control+spacebar
com.facebook.fbvscode-insiders ["control"] control+spacebar
com.microsoft.VSCode ["control"] control+spacebar
com.microsoft.VSCodeInsiders ["control"] control+spacebar
com.todesktop.230313mzl4w4u92 ["control"] control+spacebar
com.vscodium ["control"] control+spacebar
CHORDS

    _assert_eq "karabiner: the Ctrl+Space exception names the VS Code apps and nothing else" \
      'true' \
      "$(jq '
        [.profiles[] | select(.name == "Windows (Dotfiles)") | .complex_modifications.rules[]] as $rules
        | ($rules[] | select(.description == "Space (Ctrl) [Only VS Code]") | .manipulators[0]) as $space
        | ($rules[] | select(.description == "Alt-Shift-H/J/K/L [Only VS Code]") | .manipulators[0]) as $pane
        | $space.conditions == $pane.conditions and $space.from.modifiers.optional == ["caps_lock"]
      ' "$karabiner_src")"

    karabiner_ctrl_arrow_vscode_exemptions=$(
      jq -r '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description as $desc | [
              "Left Arrow (Ctrl+Shift)",
              "Left Arrow (Ctrl)",
              "Right Arrow (Ctrl+Shift)",
              "Right Arrow (Ctrl)"
            ] | index($desc))
          | .manipulators[0].conditions[0].bundle_identifiers as $bundles
          | select(vscode_bundle_ids | all(. as $bundle | $bundles | index($bundle)))
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Windows Ctrl-arrow rules exempt VS Code apps" \
      "4" "$karabiner_ctrl_arrow_vscode_exemptions"

    karabiner_pane_move_transports=$(
      jq -c '[
        .profiles[]
        | select(.name == "Windows (Dotfiles)")
        | .complex_modifications.rules[]
        | select(.description == "Alt-Shift-H/J/K/L [Only VS Code]")
        | .manipulators[]
        | {from: .from.key_code, to: .to[0].key_code}
      ] | sort_by(.from)' "$karabiner_src"
    )
    _assert_eq "karabiner: Alt-Shift-H/J/K/L use the reserved VS Code transports" \
      '[{"from":"h","to":"f16"},{"from":"j","to":"f17"},{"from":"k","to":"f18"},{"from":"l","to":"f19"}]' \
      "$karabiner_pane_move_transports"

    karabiner_pane_move_transport_errors=$(
      jq -c '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description == "Alt-Shift-H/J/K/L [Only VS Code]")
          | .manipulators[]
          | select(
              .from.modifiers.mandatory != ["option", "shift"]
              or (.from.modifiers.optional // []) != []
              or (.to | length) != 1
              or (.to[0] | has("modifiers"))
              or (.conditions | length) != 1
              or .conditions[0].type != "frontmost_application_if"
              or (.conditions[0].bundle_identifiers | sort) != (vscode_bundle_ids | sort)
            )
          | .from.key_code
        ] | sort
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: pane-move transports are exact and VS Code-only" \
      '[]' "$karabiner_pane_move_transport_errors"

    karabiner_pane_move_transport_collisions=$(
      jq '[
        .profiles[]
        | select(.name == "Windows (Dotfiles)")
        | .complex_modifications.rules[]
        | select(.description != "Alt-Shift-H/J/K/L [Only VS Code]")
        | .manipulators[].to[]?
        | select(.key_code == "f16" or .key_code == "f17" or .key_code == "f18" or .key_code == "f19")
      ] | length' "$karabiner_src"
    )
    _assert_eq "karabiner: F16-F19 are reserved for pane movement" \
      "0" "$karabiner_pane_move_transport_collisions"

    # macOS takes screenshots with Shift+Cmd+3/4/5, and with Ctrl it copies them.
    # The Dock rules accept any extra modifier, so these must match before them.
    for karabiner_key in 3 4 5; do
      while read -r karabiner_app karabiner_mods karabiner_want; do
        _assert_eq "karabiner: $karabiner_mods + $karabiner_key in $karabiner_app" \
          "${karabiner_want/KEY/$karabiner_key}" \
          "$(_karabiner_chord "$karabiner_app" "$karabiner_key" "$karabiner_mods")"
      done <<'CHORDS'
com.apple.finder ["command","shift"] command+shift+KEY
com.microsoft.VSCode ["command","shift"] command+shift+KEY
com.apple.finder ["command","shift","control"] command+shift+control+KEY
com.github.wez.wezterm ["command","shift"] raw
com.parallels.desktop.console ["command","shift"] raw
com.microsoft.rdc.macos ["command","shift"] raw
CHORDS
    done

    # The same apps as for the Dock rules, no other extra modifier than Ctrl.
    _assert_eq "karabiner: screenshot keys leave out exactly the apps that the Dock rules leave out" \
      '[true,true,true]' \
      "$(jq -c '
        [.profiles[] | select(.name == "Windows (Dotfiles)") | .complex_modifications.rules[]] as $rules
        | [
            $rules[]
            | select(.description == "3/4/5 (Shift+Cmd) [Screenshots]")
            | .manipulators[]
            | . as $shot
            | [
                $rules[].manipulators[]
                | select(.from.key_code == $shot.from.key_code and .from.modifiers.mandatory == ["command"])
              ] as $dock
            | ($dock | length) == 1
              and $dock[0].conditions == $shot.conditions
              and $shot.from.modifiers.optional == ["caps_lock", "control"]
          ]' "$karabiner_src")"

    karabiner_home_end_vscode_exemptions=$(
      jq -r '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description as $desc | [
              "Home (Ctrl+Shift)",
              "Home (Shift)",
              "Home (Ctrl)",
              "Home",
              "End (Ctrl+Shift)",
              "End (Shift)",
              "End (Ctrl)",
              "End"
            ] | index($desc))
          | .manipulators[0].conditions[0].bundle_identifiers as $bundles
          | select(vscode_bundle_ids | all(. as $bundle | $bundles | index($bundle)))
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Windows Home/End rules exempt VS Code apps" \
      "8" "$karabiner_home_end_vscode_exemptions"

    karabiner_clipboard_vscode_mappings=$(
      jq -r '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description as $desc | ["C (Ctrl)", "V (Ctrl)"] | index($desc))
          | .manipulators[]
          | select(.from.modifiers.mandatory == ["control"])
          | select(.to[0].modifiers == ["command"])
          | select(.to[0].key_code == .from.key_code)
          | .conditions[]
          | select(.type == "frontmost_application_unless")
          | .bundle_identifiers as $bundles
          | select(vscode_bundle_ids | all(. as $bundle | $bundles | index($bundle) | not))
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: Windows profile owns VS Code Ctrl+C/V to Cmd+C/V remapping" \
      "2" "$karabiner_clipboard_vscode_mappings"

    karabiner_vscode_ctrl_letter_mappings=$(
      jq -c '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[].manipulators[]
          | select(.from.key_code | test("^[a-z]$"))
          | select(.from.modifiers.mandatory == ["control"])
          | select(.to[0].key_code == .from.key_code)
          | select(.to[0].modifiers == ["command"])
          | select(any(.conditions[];
              .type == "frontmost_application_unless"
              and (.bundle_identifiers as $bundles
                | vscode_bundle_ids
                | all(. as $bundle | $bundles | index($bundle) | not))))
          | .from.key_code
        ] | unique | sort
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: VS Code Ctrl-letter translation inventory is explicit" \
      '["a","b","c","f","g","i","n","o","p","r","s","t","u","v","w","x","y","z"]' \
      "$karabiner_vscode_ctrl_letter_mappings"

    karabiner_ctrl_slash_vscode_mapping=$(
      jq -r '
        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description == "/ (Ctrl) [+Terminal Emulators]")
          | .manipulators[]
          | select(.from.key_code == "slash")
          | select(.from.modifiers.mandatory == ["control"])
          | select(.to[0].key_code == "slash")
          | select(.to[0].modifiers == ["command"])
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: VS Code Ctrl+slash translation stays explicit" \
      "1" "$karabiner_ctrl_slash_vscode_mapping"

    karabiner_shift_c_vscode_mapping=$(
      jq -r '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description == "C (Ctrl+Shift) [Only Terminal Emulators]")
          | .manipulators[]
          | select(.from.key_code == "c")
          | select(.from.modifiers.mandatory == ["control", "shift"])
          | select(.to[0].key_code == "c")
          | select(.to[0].modifiers == ["command"])
          | .conditions[]
          | select(.type == "frontmost_application_if")
          | .bundle_identifiers as $bundles
          | select(vscode_bundle_ids | all(. as $bundle | $bundles | index($bundle)))
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: VS Code Ctrl+Shift+C remains copy" \
      "1" "$karabiner_shift_c_vscode_mapping"

    karabiner_shift_v_vscode_mapping=$(
      jq -r '
        def vscode_bundle_ids:
          [
            "^com\\.facebook\\.fbvscode$",
            "^com\\.facebook\\.fbvscode-insiders$",
            "^com\\.microsoft\\.VSCode$",
            "^com\\.microsoft\\.VSCodeInsiders$",
            "^com\\.todesktop\\.230313mzl4w4u92$",
            "^com\\.vscodium$"
          ];

        [
          .profiles[]
          | select(.name == "Windows (Dotfiles)")
          | .complex_modifications.rules[]
          | select(.description == "V (Ctrl+Shift) [Only VS Code]")
          | .manipulators[]
          | select(.from.key_code == "v")
          | select(.from.modifiers.mandatory == ["control", "shift"])
          | select(.to[0].key_code == "f20")
          | select((.to[0] | has("modifiers")) | not)
          | .conditions[]
          | select(.type == "frontmost_application_if")
          | .bundle_identifiers as $bundles
          | select(vscode_bundle_ids | all(. as $bundle | $bundles | index($bundle)))
        ] | length
      ' "$karabiner_src"
    )
    _assert_eq "karabiner: VS Code Ctrl+Shift+V uses a private transport" \
      "1" "$karabiner_shift_v_vscode_mapping"
  else
    echo "  SKIP: Karabiner source assertions (jq unavailable)"
  fi

  echo ""
  echo "=== Karabiner merge hook ==="

  if command -v jq >/dev/null 2>&1; then
    karabiner_home=$(_tmpdir)
    karabiner_bin=$(_tmpdir)
    mkdir -p \
      "$karabiner_home/.config/dot/merge-hooks.d/karabiner/profiles.d" \
      "$karabiner_home/.config/karabiner" \
      "$karabiner_home/Applications/Karabiner-Elements.app" \
      "$karabiner_bin"
    cat >"$karabiner_home/.config/dot/merge-hooks.d/karabiner/profiles.d/10-profiles.json" <<'JSON'
{
    "profiles": [
        {
            "name": "Source Replacement",
            "selected": true
        },
        {
            "name": "Source Only"
        }
    ]
}
JSON
    cat >"$karabiner_home/.config/karabiner/karabiner.json" <<'JSON'
{
    "profiles": [
        {
            "name": "Local Only"
        },
        {
            "name": "Source Replacement",
            "selected": false,
            "stale": true
        }
    ]
}
JSON
    cat >"$karabiner_bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' Darwin
EOF
    chmod +x "$karabiner_bin/uname"
    _run_karabiner_merge_for_test() {
      unset -f merge 2>/dev/null
      # shellcheck source=/dev/null
      . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/karabiner.sh"
      merge
    }
    karabiner_ok_status=0
    HOME="$karabiner_home" PATH="$karabiner_bin:$PATH" _run_karabiner_merge_for_test || karabiner_ok_status=$?
    _assert_exit "karabiner merge: successful merge reports success" \
      0 "$karabiner_ok_status"
    karabiner_output=$(jq -c . "$karabiner_home/.config/karabiner/karabiner.json")
    _assert_contains "karabiner merge: local-only profile preserved" \
      '{"name":"Local Only"}' "$karabiner_output"
    _assert_contains "karabiner merge: matching profile is replaced but stays unselected" \
      '{"name":"Source Replacement","selected":false}' "$karabiner_output"
    _assert_not_contains "karabiner merge: stale local profile copy removed" \
      '"stale":true' "$karabiner_output"
    _assert_contains "karabiner merge: source-only profile appended" \
      '{"name":"Source Only"}' "$karabiner_output"

    # A replaced file has another inode number.
    karabiner_inode=$(ls -i "$karabiner_home/.config/karabiner/karabiner.json")
    HOME="$karabiner_home" PATH="$karabiner_bin:$PATH" _run_karabiner_merge_for_test
    _assert_exit "karabiner merge: repeated merge reports success" 0 "$?"
    _assert_eq "karabiner merge: unchanged config is not replaced" \
      "$karabiner_inode" "$(ls -i "$karabiner_home/.config/karabiner/karabiner.json")"
    _assert_eq "karabiner merge: unchanged config leaves no temporary file" \
      "karabiner.json" "$(ls -A "$karabiner_home/.config/karabiner")"

    printf '%s\n' '{"global": {"mine": 1}, "profiles": [{"name": "Local Only"}]}' >"$karabiner_home/.config/karabiner/karabiner.json"
    HOME="$karabiner_home" PATH="$karabiner_bin:$PATH" _run_karabiner_merge_for_test
    _assert_eq "karabiner: keeps the owner's other settings" '{"mine":1}' "$(jq -c .global "$karabiner_home/.config/karabiner/karabiner.json")"
    # A profile without the key is not selected; a new one brings its own value.
    printf '%s\n' '{"profiles": [{"name": "Local Only", "selected": true}, {"name": "Source Only"}]}' \
      >"$karabiner_home/.config/karabiner/karabiner.json"
    printf '%s\n' '{"profiles": [{"name": "Source Only", "selected": true}, {"name": "Source New", "selected": true}]}' \
      >"$karabiner_home/.config/dot/merge-hooks.d/karabiner/profiles.d/10-profiles.json"
    HOME="$karabiner_home" PATH="$karabiner_bin:$PATH" _run_karabiner_merge_for_test
    _assert_eq "karabiner merge: only a new profile brings its selection" \
      '[{"name":"Local Only","selected":true},{"name":"Source Only"},{"name":"Source New","selected":true}]' \
      "$(jq -c .profiles "$karabiner_home/.config/karabiner/karabiner.json")"

    # An edit saved while the merge runs survives, whether or not the merge had
    # something to change. A `jq` that saves one first stands in for that.
    karabiner_real_jq=$(command -v jq)
    cat >"$karabiner_bin/jq" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" --slurpfile "* ]]; then
  printf '%s\n' '{"profiles": [{"name": "Saved Meanwhile"}]}' >"$karabiner_home/.config/karabiner/karabiner.json"
fi
exec "$karabiner_real_jq" "\$@"
EOF
    chmod +x "$karabiner_bin/jq"
    karabiner_converged=$(cat "$karabiner_home/.config/karabiner/karabiner.json")
    for karabiner_race in converged changed; do
      karabiner_expected_status=0
      printf '%s\n' "$karabiner_converged" >"$karabiner_home/.config/karabiner/karabiner.json"
      if [[ $karabiner_race == changed ]]; then
        karabiner_expected_status=1
        printf '%s\n' '{"profiles": [{"name": "Local Only"}]}' \
          >"$karabiner_home/.config/karabiner/karabiner.json"
      fi
      karabiner_race_status=0
      HOME="$karabiner_home" PATH="$karabiner_bin:$PATH" \
        _run_karabiner_merge_for_test >/dev/null 2>&1 || karabiner_race_status=$?
      _assert_exit "karabiner merge: edit during a merge ($karabiner_race) reports a lost race only" \
        "$karabiner_expected_status" "$karabiner_race_status"
      _assert_file_content "karabiner merge: edit during a merge ($karabiner_race) survives" \
        '{"profiles": [{"name": "Saved Meanwhile"}]}' \
        "$karabiner_home/.config/karabiner/karabiner.json"
      _assert_eq "karabiner merge: edit during a merge ($karabiner_race) leaves no temporary file" \
        "karabiner.json" "$(ls -A "$karabiner_home/.config/karabiner")"
    done
    unset -f _run_karabiner_merge_for_test merge 2>/dev/null
  else
    echo "  SKIP: Karabiner merge hook assertions (jq unavailable)"
  fi

  echo ""
  echo "=== Karabiner merge hook failure paths ==="

  if command -v jq >/dev/null 2>&1; then
    _run_karabiner_fail_merge_for_test() {
      unset -f merge 2>/dev/null
      # shellcheck source=/dev/null
      . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/karabiner.sh"
      merge
    }
    karabiner_fail_home=$(_tmpdir)
    karabiner_fail_bin=$(_tmpdir)
    mkdir -p \
      "$karabiner_fail_home/.config/dot/merge-hooks.d/karabiner/profiles.d" \
      "$karabiner_fail_home/.config/karabiner" \
      "$karabiner_fail_home/Applications/Karabiner-Elements.app" \
      "$karabiner_fail_bin"
    cat >"$karabiner_fail_bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' Darwin
EOF
    chmod +x "$karabiner_fail_bin/uname"

    # Build failure: an invalid source profile cannot be combined, so the
    # existing config must stay untouched and the hook must fail.
    printf '%s\n' '{ invalid json' \
      >"$karabiner_fail_home/.config/dot/merge-hooks.d/karabiner/profiles.d/10-broken.json"
    printf '%s\n' '{"profiles": [{"name": "Local Only"}]}' \
      >"$karabiner_fail_home/.config/karabiner/karabiner.json"
    karabiner_fail_status=0
    karabiner_fail_output=$(HOME="$karabiner_fail_home" PATH="$karabiner_fail_bin:$PATH" \
      _run_karabiner_fail_merge_for_test 2>&1) || karabiner_fail_status=$?
    _assert_exit "karabiner merge: source build failure fails the hook" \
      1 "$karabiner_fail_status"
    _assert_contains "karabiner merge: source build failure is reported" \
      "Karabiner source merge failed" "$karabiner_fail_output"
    _assert_file_content "karabiner merge: source build failure keeps existing config" \
      '{"profiles": [{"name": "Local Only"}]}' \
      "$karabiner_fail_home/.config/karabiner/karabiner.json"

    # Merge failure: valid sources cannot merge into a corrupt local config,
    # so the corrupt file must stay untouched and the hook must fail.
    printf '%s\n' '{"profiles": [{"name": "Source Only"}]}' \
      >"$karabiner_fail_home/.config/dot/merge-hooks.d/karabiner/profiles.d/10-broken.json"
    printf '%s\n' '{ corrupt local config' \
      >"$karabiner_fail_home/.config/karabiner/karabiner.json"
    karabiner_fail_status=0
    karabiner_fail_output=$(HOME="$karabiner_fail_home" PATH="$karabiner_fail_bin:$PATH" \
      _run_karabiner_fail_merge_for_test 2>&1) || karabiner_fail_status=$?
    _assert_exit "karabiner merge: local merge failure fails the hook" \
      1 "$karabiner_fail_status"
    _assert_contains "karabiner merge: local merge failure is reported" \
      "Karabiner merge failed" "$karabiner_fail_output"
    _assert_file_content "karabiner merge: local merge failure keeps existing config" \
      '{ corrupt local config' \
      "$karabiner_fail_home/.config/karabiner/karabiner.json"
    unset -f _run_karabiner_fail_merge_for_test merge 2>/dev/null
  else
    echo "  SKIP: Karabiner merge hook failure paths (jq unavailable)"
  fi

  echo ""
  echo "=== iTerm2 merge hook ==="

  iterm2_home=$(_tmpdir)
  iterm2_bin=$(_tmpdir)
  iterm2_defaults_log="$iterm2_home/defaults.log"
  mkdir -p \
    "$iterm2_home/.config/dot/merge-hooks.d/iterm2/defaults.d" \
    "$iterm2_home/.config/dot/merge-hooks.d/iterm2/profiles.d" \
    "$iterm2_home/Applications/iTerm.app" \
    "$iterm2_home/Library/Application Support/iTerm2/DynamicProfiles" \
    "$iterm2_bin"
  printf '%s\n' '{"Profiles": [{"Name": "Dotfiles", "Guid": "custom"}]}' \
    >"$iterm2_home/.config/dot/merge-hooks.d/iterm2/profiles.d/10-dotfiles-dyn-profile.json"
  cat >"$iterm2_home/.config/dot/merge-hooks.d/iterm2/defaults.d/10-preferences.tsv" <<'EOF'
com.googlecode.iterm2	ApplePressAndHoldEnabled	bool	false
com.googlecode.iterm2	TabStyleWithAutomaticOption	int	5
com.googlecode.iterm2	AppleWindowTabbingMode	string	manual
com.googlecode.iterm2	PointerActions	plist	{ "Button,1,1,," = { Action = kContextMenuPointerAction; }; }
EOF
  cat >"$iterm2_bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' Darwin
EOF
  cat >"$iterm2_bin/defaults" <<'EOF'
#!/usr/bin/env bash
{
  first=true
  for arg in "$@"; do
    if $first; then
      first=false
    else
      printf '\t'
    fi
    printf '%s' "$arg"
  done
  printf '\n'
} >>"$DOT_TEST_DEFAULTS_LOG"
EOF
  chmod +x "$iterm2_bin/uname" "$iterm2_bin/defaults"
  _run_iterm2_merge_for_test() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/iterm2.sh"
    merge
  }

  : >"$iterm2_defaults_log"
  iterm2_missing_double_output=$(HOME="$iterm2_home" \
    PATH="$iterm2_bin:$PATH" \
    DOT_TEST_DEFAULTS_LOG="$iterm2_defaults_log" \
    _run_iterm2_merge_for_test 2>&1)
  _assert_eq "iterm2 defaults: test mode requires an explicit double" \
    "" "$(cat "$iterm2_defaults_log")"
  _assert_contains "iterm2 defaults: missing test double is reported" \
    "test defaults" "$iterm2_missing_double_output"

  : >"$iterm2_defaults_log"
  iterm2_non_account_output=$(DOT_TEST=0 HOME="$iterm2_home" \
    PATH="$iterm2_bin:$PATH" \
    DOT_TEST_DEFAULTS_LOG="$iterm2_defaults_log" \
    _run_iterm2_merge_for_test 2>&1)
  _assert_eq "iterm2 defaults: non-account HOME leaves preferences untouched" \
    "" "$(cat "$iterm2_defaults_log")"
  _assert_contains "iterm2 defaults: non-account HOME is reported" \
    "account home" "$iterm2_non_account_output"

  : >"$iterm2_defaults_log"
  iterm2_ok_status=0
  HOME="$iterm2_home" \
    PATH="$iterm2_bin:$PATH" \
    DOT_TEST_DEFAULTS="$iterm2_bin/defaults" \
    DOT_TEST_DEFAULTS_LOG="$iterm2_defaults_log" \
    _run_iterm2_merge_for_test || iterm2_ok_status=$?
  unset -f _run_iterm2_merge_for_test merge 2>/dev/null
  _assert_exit "iterm2 merge: successful merge reports success" \
    0 "$iterm2_ok_status"
  _assert_file_content "iterm2: dynamic profile copied" \
    '{"Profiles": [{"Name": "Dotfiles", "Guid": "custom"}]}' \
    "$iterm2_home/Library/Application Support/iTerm2/DynamicProfiles/dotfiles-dyn-profile.json"
  iterm2_defaults_output=$(cat "$iterm2_defaults_log")
  _assert_contains "iterm2 defaults: key repeat policy applied" \
    $'write\tcom.googlecode.iterm2\tApplePressAndHoldEnabled\t-bool\tfalse' \
    "$iterm2_defaults_output"
  _assert_contains "iterm2 defaults: tab style policy applied" \
    $'write\tcom.googlecode.iterm2\tTabStyleWithAutomaticOption\t-int\t5' \
    "$iterm2_defaults_output"
  _assert_contains "iterm2 defaults: window tabbing policy applied" \
    $'write\tcom.googlecode.iterm2\tAppleWindowTabbingMode\t-string\tmanual' \
    "$iterm2_defaults_output"
  _assert_contains "iterm2 defaults: pointer actions policy applied" \
    $'write\tcom.googlecode.iterm2\tPointerActions\t{' \
    "$iterm2_defaults_output"

  echo ""
  echo "=== iTerm2 profiles failure path ==="

  # Declared profiles that cannot install must fail the hook, while the
  # defaults step still runs so preferences are not skipped.
  iterm2_fail_home=$(_tmpdir)
  iterm2_fail_bin=$(_tmpdir)
  iterm2_fail_log="$iterm2_fail_home/defaults.log"
  mkdir -p \
    "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/defaults.d" \
    "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/profiles.d" \
    "$iterm2_fail_home/Applications/iTerm.app" \
    "$iterm2_fail_bin"
  printf '%s\n' '{"Profiles": [{"Name": "Dotfiles", "Guid": "custom"}]}' \
    >"$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/profiles.d/10-dotfiles-dyn-profile.json"
  mkdir -p "$iterm2_fail_home/Library/Application Support/iTerm2"
  : >"$iterm2_fail_home/Library/Application Support/iTerm2/DynamicProfiles"
  printf '%s\t%s\t%s\t%s\n' 'com.googlecode.iterm2' 'ApplePressAndHoldEnabled' 'bool' 'false' \
    >"$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/defaults.d/10-preferences.tsv"
  cat >"$iterm2_fail_bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' Darwin
EOF
  cat >"$iterm2_fail_bin/defaults" <<'EOF'
#!/usr/bin/env bash
{
  first=true
  for arg in "$@"; do
    if $first; then
      first=false
    else
      printf '\t'
    fi
    printf '%s' "$arg"
  done
  printf '\n'
} >>"$DOT_TEST_DEFAULTS_LOG"
EOF
  chmod +x "$iterm2_fail_bin/uname" "$iterm2_fail_bin/defaults"
  _run_iterm2_fail_merge_for_test() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/iterm2.sh"
    merge
  }
  : >"$iterm2_fail_log"
  iterm2_fail_status=0
  iterm2_fail_output=$(HOME="$iterm2_fail_home" \
    PATH="$iterm2_fail_bin:$PATH" \
    DOT_TEST_DEFAULTS="$iterm2_fail_bin/defaults" \
    DOT_TEST_DEFAULTS_LOG="$iterm2_fail_log" \
    _run_iterm2_fail_merge_for_test 2>&1) || iterm2_fail_status=$?
  unset -f _run_iterm2_fail_merge_for_test merge 2>/dev/null
  _assert_exit "iterm2 profiles: uninstallable profiles fail the hook" \
    1 "$iterm2_fail_status"
  _assert_contains "iterm2 profiles: failure is reported" \
    "iTerm2 dynamic profiles failed" "$iterm2_fail_output"
  _assert_contains "iterm2 profiles: defaults still apply after profiles failure" \
    $'write\tcom.googlecode.iterm2\tApplePressAndHoldEnabled\t-bool\tfalse' \
    "$(cat "$iterm2_fail_log")"

  echo ""
  echo "=== iTerm2 defaults-only path ==="

  # Preferences that cannot be read must not pass for no preferences.
  rm -f "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/profiles.d/10-dotfiles-dyn-profile.json"
  if _test_make_unreadable "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/defaults.d/10-preferences.tsv"; then
    iterm2_fail_status=0
    (
      unset -f merge 2>/dev/null
      # shellcheck source=/dev/null
      . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/iterm2.sh"
      HOME="$iterm2_fail_home" PATH="$iterm2_fail_bin:$PATH" \
        DOT_TEST_DEFAULTS="$iterm2_fail_bin/defaults" \
        DOT_TEST_DEFAULTS_LOG="$iterm2_fail_log" merge
    ) >/dev/null 2>&1 || iterm2_fail_status=$?
    _assert_exit "iterm2 defaults: unreadable preferences fail the hook" \
      1 "$iterm2_fail_status"
    chmod 600 "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/defaults.d/10-preferences.tsv"
  else
    echo "  SKIP: unreadable iTerm2 preferences (this account reads every file)"
  fi

  # With no profiles declared, a missing DynamicProfiles directory is not a
  # failure: there is nothing to install, and defaults still apply.
  rm -f "$iterm2_fail_home/.config/dot/merge-hooks.d/iterm2/profiles.d/10-dotfiles-dyn-profile.json"
  _run_iterm2_fail_merge_for_test() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/iterm2.sh"
    merge
  }
  : >"$iterm2_fail_log"
  iterm2_fail_status=0
  iterm2_fail_output=$(HOME="$iterm2_fail_home" \
    PATH="$iterm2_fail_bin:$PATH" \
    DOT_TEST_DEFAULTS="$iterm2_fail_bin/defaults" \
    DOT_TEST_DEFAULTS_LOG="$iterm2_fail_log" \
    _run_iterm2_fail_merge_for_test 2>&1) || iterm2_fail_status=$?
  unset -f _run_iterm2_fail_merge_for_test merge 2>/dev/null
  _assert_exit "iterm2 profiles: no declared profiles succeeds without destination dir" \
    0 "$iterm2_fail_status"
  _assert_not_contains "iterm2 profiles: no declared profiles reports no failure" \
    "dynamic profiles failed" "$iterm2_fail_output"
  _assert_contains "iterm2 profiles: defaults still apply without declared profiles" \
    $'write\tcom.googlecode.iterm2\tApplePressAndHoldEnabled\t-bool\tfalse' \
    "$(cat "$iterm2_fail_log")"

  echo ""
  echo "=== SSH server config merge hook ==="

  _SSHD_HOOK="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/sshd.sh"
  SSHD_TEST_ROOT="$TEST_HOME/sshd-root"
  # Stands in for Termnav's shdeps-resolved share/termnav/sshd_config.
  SSHD_SOURCE="$TEST_HOME/termnav-share/sshd_config"
  SSHD_DEST="$SSHD_TEST_ROOT/sshd_config.d/60-termnav-relay.conf"
  SSHD_PENDING="$SSHD_TEST_ROOT/.60-termnav-relay.reload-pending"
  SSHD_LOG="$TEST_HOME/sshd-merge.log"
  sshd_tool_present_impl=$(declare -f _dot_tool_present)

  _run_sshd_merge() {
    unset -f merge _sshd_effective_uid _sshd_config_root _sshd_ready \
      _sshd_set_owner _sshd_fragment_source 2>/dev/null
    # shellcheck source=/dev/null
    . "$_SSHD_HOOK"
    # Stubs must follow the source line: the hook re-sources compat.sh, which
    # would otherwise restore the real tool probe.
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _dot_tool_present() { return "${SSHD_TOOL_STATUS:-0}"; }
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _sshd_effective_uid() { printf '%s\n' "${SSHD_TEST_UID:-0}"; }
    _sshd_is_termux() { return "${SSHD_ANDROID_STATUS:-1}"; }
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _sshd_config_root() { printf '%s\n' "$SSHD_TEST_ROOT"; }
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _sshd_ready() {
      printf 'ready:%s\n' "$1" >>"$SSHD_LOG"
      return "${SSHD_READY_STATUS:-0}"
    }
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _sshd_set_owner() { printf 'owner:%s\n' "$1" >>"$SSHD_LOG"; }
    # shellcheck disable=SC2329 # Invoked indirectly by merge.
    _sshd_fragment_source() {
      [[ "${SSHD_TERMNAV_STATUS:-0}" == 0 ]] || return 1
      printf '%s\n' "$SSHD_SOURCE"
    }
    merge
  }

  # Service-manager stubs are active for every case, so a guard that failed to
  # stop the hook would show up in the log instead of reaching the host's sshd.
  # shellcheck disable=SC2329 # Invoked indirectly by the hook under test.
  sshd() {
    printf 'validate:%s\n' "$*" >>"$SSHD_LOG"
    [[ "$1" == -T ]] &&
      printf '%s TERMNAV_PARENT_RELAY\n' "${SSHD_EFFECTIVE_KEY:-acceptenv}"
    return "${SSHD_VALIDATE_STATUS:-0}"
  }
  # shellcheck disable=SC2329 # Invoked indirectly by the hook under test.
  systemctl() {
    printf 'systemctl:%s\n' "$*" >>"$SSHD_LOG"
    case "$1:${3:-$2}" in
      is-active:sshd.service) return "${SSHD_SERVICE_STATUS:-0}" ;;
      is-active:ssh.service) return "${SSH_SERVICE_STATUS:-1}" ;;
      reload:*) return "${SSHD_RELOAD_STATUS:-0}" ;;
    esac
    return 1
  }
  # shellcheck disable=SC2329 # Invoked indirectly by the hook under test.
  service() {
    printf 'service:%s\n' "$*" >>"$SSHD_LOG"
    case "$1:$2" in
      sshd:status) return "${SSHD_SYSV_STATUS:-1}" ;;
      ssh:status) return "${SSH_SYSV_STATUS:-1}" ;;
      *:reload) return "${SSHD_RELOAD_STATUS:-0}" ;;
    esac
    return 1
  }
  # shellcheck disable=SC2329 # Invoked indirectly by the hook under test.
  launchctl() {
    printf 'launchctl:%s\n' "$*" >>"$SSHD_LOG"
    case "$1:$2" in
      print:system/com.openssh.sshd) return "${SSHD_LAUNCHD_STATUS:-1}" ;;
      kickstart:-k) return "${SSHD_RELOAD_STATUS:-0}" ;;
    esac
    return 1
  }
  export SSHD_VALIDATE_STATUS=0 SSHD_SERVICE_STATUS=0 SSH_SERVICE_STATUS=1
  export SSHD_SYSV_STATUS=1 SSH_SYSV_STATUS=1 SSHD_LAUNCHD_STATUS=1
  export SSHD_RELOAD_STATUS=0 SSHD_LOG

  # Guard cases below run against an otherwise installable host, so each
  # asserts that the hook stopped before touching sshd, not merely that the
  # destination happens to be missing.
  rm -rf "$SSHD_TEST_ROOT" "${SSHD_SOURCE%/*}"
  mkdir -p "${SSHD_SOURCE%/*}" "$SSHD_TEST_ROOT/sshd_config.d"
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  printf 'Port 22\n' >"$SSHD_TEST_ROOT/sshd_config"

  sshd_adapter_request=$(
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$_SSHD_HOOK"
    # shellcheck disable=SC2329 # Invoked by the adapter under test.
    dot_shdeps_dep_file() { printf '%s\n' "$*"; }
    _sshd_fragment_source
  )
  _assert_eq "sshd hook: resolves the fragment Termnav ships" \
    "cgraf78/termnav share/termnav/sshd_config" "$sshd_adapter_request"

  _sshd_guard_case() {
    local name="$1" output status=0
    : >"$SSHD_LOG"
    output=$(_run_sshd_merge 2>&1) || status=$?
    _assert_exit "sshd hook: $name is a successful no-op" 0 "$status"
    _assert_eq "sshd hook: $name is silent" "" "$output"
    _assert_eq "sshd hook: $name never runs sshd or installs" \
      "" "$(awk '!/^ready:/' "$SSHD_LOG")"
    _assert_file_missing "sshd hook: $name creates no fragment" "$SSHD_DEST"
  }

  export SSHD_TOOL_STATUS=1
  _sshd_guard_case "absent sshd"
  _assert_eq "sshd hook: absent sshd skips the readiness probe" \
    "" "$(cat "$SSHD_LOG")"
  export SSHD_TOOL_STATUS=0

  export SSHD_TERMNAV_STATUS=1
  _sshd_guard_case "unresolved Termnav"
  export SSHD_TERMNAV_STATUS=0

  rm -rf "$SSHD_TEST_ROOT/sshd_config.d"
  _sshd_guard_case "missing include directory"
  mkdir -p "$SSHD_TEST_ROOT/sshd_config.d"

  export SSHD_READY_STATUS=1
  _sshd_guard_case "unready server"
  export SSHD_READY_STATUS=0

  export SSHD_EFFECTIVE_KEY=AcceptEnv
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_file_exists \
    "sshd hook: accepts title-case OpenSSH effective keys" "$SSHD_DEST"
  _assert_eq "sshd hook: installs Termnav's exact fragment" \
    "$(cat "$SSHD_SOURCE")" "$(cat "$SSHD_DEST")"
  sshd_mode=$(stat -c '%a' "$SSHD_DEST" 2>/dev/null ||
    stat -f '%Lp' "$SSHD_DEST")
  _assert_eq "sshd hook: installs system config mode" "644" "$sshd_mode"
  sshd_log=$(cat "$SSHD_LOG")
  _assert_contains "sshd hook: validates full server config" \
    "validate:-t -f $SSHD_TEST_ROOT/sshd_config" "$sshd_log"
  _assert_contains "sshd hook: checks effective AcceptEnv policy" \
    "validate:-T -f $SSHD_TEST_ROOT/sshd_config" "$sshd_log"
  _assert_contains "sshd hook: sets root ownership through adapter" \
    "owner:" "$sshd_log"
  _assert_contains "sshd hook: reloads active sshd service" \
    "systemctl:reload sshd.service" "$sshd_log"

  export SSHD_EFFECTIVE_KEY=acceptenv
  : >"$SSHD_LOG"
  sshd_unchanged_output=$(_run_sshd_merge 2>&1)
  _assert_eq "sshd hook: present fragment performs no validation or reload" \
    "" "$(awk '!/^ready:/' "$SSHD_LOG")"
  _assert_eq "sshd hook: present fragment is silent" "" "$sshd_unchanged_output"

  # A Termnav release that edits its fragment must reach hosts that already
  # carry an older copy, including the pre-extraction dotfiles copy.
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# update\n' >"$SSHD_SOURCE"
  export SSHD_SERVICE_STATUS=1 SSH_SERVICE_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_contains "sshd hook: updates changed fragment" \
    "# update" "$(cat "$SSHD_DEST")"
  _assert_contains "sshd hook: reloads Debian ssh service fallback" \
    "systemctl:reload ssh.service" "$(cat "$SSHD_LOG")"

  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# sysv\n' >"$SSHD_SOURCE"
  export SSHD_SERVICE_STATUS=1 SSH_SERVICE_STATUS=1 SSHD_SYSV_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_contains "sshd hook: reloads active SysV sshd service" \
    "service:sshd reload" "$(cat "$SSHD_LOG")"

  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# launchd\n' >"$SSHD_SOURCE"
  export SSHD_SYSV_STATUS=1 SSHD_LAUNCHD_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_contains "sshd hook: reloads active macOS launchd service" \
    "launchctl:kickstart -k system/com.openssh.sshd" "$(cat "$SSHD_LOG")"
  # macOS Includes sshd_config.d/* with no suffix, so any staging, backup, or
  # marker file left there would be parsed as live policy.
  _assert_eq "sshd hook: include directory holds only the fragment" \
    "60-termnav-relay.conf" "$(ls -A "$SSHD_TEST_ROOT/sshd_config.d")"
  _assert_file_missing "sshd hook: successful activation clears pending marker" \
    "$SSHD_PENDING"

  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# stopped\n' >"$SSHD_SOURCE"
  export SSHD_LAUNCHD_STATUS=1
  : >"$SSHD_LOG"
  sshd_stopped_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_stopped_status=$?
  _assert_exit "sshd hook: stopped server is a successful install" \
    0 "$sshd_stopped_status"
  _assert_contains "sshd hook: stopped server still gets the fragment" \
    "# stopped" "$(cat "$SSHD_DEST")"
  _assert_file_missing "sshd hook: stopped server leaves nothing pending" \
    "$SSHD_PENDING"

  printf 'AcceptEnv TERMNAV_PARENT_RELAY\nPermitRootLogin yes\n' >"$SSHD_SOURCE"
  : >"$SSHD_LOG"
  sshd_foreign_status=0
  sshd_foreign_output=$(_run_sshd_merge 2>&1) || sshd_foreign_status=$?
  _assert_exit "sshd hook: foreign directive is refused" 1 "$sshd_foreign_status"
  _assert_contains "sshd hook: foreign directive refusal is reported" \
    "refusing unexpected directives" "$sshd_foreign_output"
  _assert_contains "sshd hook: foreign directive never reaches sshd_config.d" \
    "# stopped" "$(cat "$SSHD_DEST")"
  _assert_eq "sshd hook: foreign directive is refused before sshd runs" \
    "" "$(awk '!/^ready:/' "$SSHD_LOG")"

  printf '# comment only\n' >"$SSHD_SOURCE"
  sshd_empty_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_empty_status=$?
  _assert_exit "sshd hook: fragment without the directive is refused" \
    1 "$sshd_empty_status"

  printf 'AcceptEnv TERMNAV_PARENT_RELAY LANG\n' >"$SSHD_SOURCE"
  sshd_foreign_var_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_foreign_var_status=$?
  _assert_exit "sshd hook: non-Termnav variable is refused" \
    1 "$sshd_foreign_var_status"

  # Termnav may grow its own namespace without a lockstep dotfiles change.
  printf 'AcceptEnv TERMNAV_PARENT_RELAY TERMNAV_FUTURE\n' >"$SSHD_SOURCE"
  sshd_namespace_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_namespace_status=$?
  _assert_exit "sshd hook: additional Termnav variables are accepted" \
    0 "$sshd_namespace_status"
  _assert_contains "sshd hook: additional Termnav variables are installed" \
    "TERMNAV_FUTURE" "$(cat "$SSHD_DEST")"

  # A run killed after the fragment changed but before activation finished
  # leaves matching bytes plus the marker; the next run must revalidate and
  # reload rather than trust the unchanged content.
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# stopped\n' >"$SSHD_SOURCE"
  cp "$SSHD_SOURCE" "$SSHD_DEST"
  : >"$SSHD_PENDING"
  export SSHD_SERVICE_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  sshd_log=$(cat "$SSHD_LOG")
  _assert_not_contains "sshd hook: interrupted activation reuses the live fragment" \
    "owner:" "$sshd_log"
  _assert_contains "sshd hook: interrupted activation is revalidated" \
    "validate:-T -f $SSHD_TEST_ROOT/sshd_config" "$sshd_log"
  _assert_contains "sshd hook: interrupted activation is reloaded" \
    "systemctl:reload sshd.service" "$sshd_log"
  _assert_file_missing "sshd hook: recovered activation clears pending marker" \
    "$SSHD_PENDING"

  : >"$SSHD_PENDING"
  export SSHD_VALIDATE_STATUS=1
  : >"$SSHD_LOG"
  sshd_interrupted_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_interrupted_status=$?
  _assert_exit "sshd hook: invalid interrupted activation propagates" \
    1 "$sshd_interrupted_status"
  _assert_not_contains "sshd hook: invalid interrupted activation does not reload" \
    "systemctl:reload" "$(cat "$SSHD_LOG")"
  rm -f "$SSHD_PENDING"

  printf 'known-good\n' >"$SSHD_DEST"
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n# rejected\n' >"$SSHD_SOURCE"
  export SSHD_VALIDATE_STATUS=1 SSHD_SERVICE_STATUS=0 SSH_SERVICE_STATUS=1
  export SSHD_LAUNCHD_STATUS=1
  : >"$SSHD_LOG"
  sshd_validation_status=0
  sshd_validation_output=$(_run_sshd_merge 2>&1) || sshd_validation_status=$?
  _assert_exit "sshd hook: validation failure propagates" 1 "$sshd_validation_status"
  _assert_contains "sshd hook: validation failure names the rejected fragment" \
    "$SSHD_DEST" "$sshd_validation_output"
  _assert_eq "sshd hook: validation failure restores previous fragment" \
    "known-good" "$(cat "$SSHD_DEST")"
  _assert_not_contains "sshd hook: validation failure does not reload" \
    "systemctl:reload" "$(cat "$SSHD_LOG")"
  _assert_file_missing "sshd hook: validation failure leaves nothing pending" \
    "$SSHD_PENDING"
  _assert_eq "sshd hook: validation failure leaves no staging files" \
    "60-termnav-relay.conf" "$(ls -A "$SSHD_TEST_ROOT/sshd_config.d")"

  # Syntax passes but the effective config lacks the variable, as when the
  # main config never Includes sshd_config.d.
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  export SSHD_VALIDATE_STATUS=0 SSHD_EFFECTIVE_KEY=setenv
  : >"$SSHD_LOG"
  sshd_unloaded_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_unloaded_status=$?
  _assert_exit "sshd hook: unloaded fragment propagates" 1 "$sshd_unloaded_status"
  _assert_eq "sshd hook: unloaded fragment restores previous fragment" \
    "known-good" "$(cat "$SSHD_DEST")"
  export SSHD_EFFECTIVE_KEY=acceptenv SSHD_VALIDATE_STATUS=1

  rm -f "$SSHD_DEST"
  : >"$SSHD_LOG"
  sshd_validation_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_validation_status=$?
  _assert_exit "sshd hook: invalid first install propagates" 1 "$sshd_validation_status"
  _assert_file_missing "sshd hook: invalid first install is removed" "$SSHD_DEST"

  export SSHD_VALIDATE_STATUS=0 SSHD_RELOAD_STATUS=1
  : >"$SSHD_LOG"
  sshd_reload_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_reload_status=$?
  _assert_exit "sshd hook: reload failure propagates" 1 "$sshd_reload_status"
  _assert_file_exists "sshd hook: validated fragment remains after reload failure" "$SSHD_DEST"
  _assert_file_exists "sshd hook: reload failure records pending activation" \
    "$SSHD_PENDING"

  export SSHD_RELOAD_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_contains "sshd hook: unchanged pending config retries reload" \
    "systemctl:reload sshd.service" "$(cat "$SSHD_LOG")"
  _assert_file_missing "sshd hook: successful retry clears pending activation" \
    "$SSHD_PENDING"

  rm -f "$SSHD_DEST"
  ln -s "$TEST_HOME/sshd-symlink-target" "$SSHD_DEST"
  : >"$SSHD_LOG"
  sshd_symlink_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_symlink_status=$?
  _assert_exit "sshd hook: symlink destination is rejected" 1 "$sshd_symlink_status"
  _assert_file_missing "sshd hook: symlink target is never created" \
    "$TEST_HOME/sshd-symlink-target"

  # Exercise the real platform/root/ownership adapters independently of the
  # installation harness, whose root destination is intentionally redirected.
  sshd_saved_prefix=${PREFIX-} sshd_had_prefix=${PREFIX+x}
  sshd_saved_svdir=${SVDIR-} sshd_had_svdir=${SVDIR+x}
  sshd_termux_adapters=$(
    # shellcheck source=/dev/null
    . "$_SSHD_HOOK"
    # shellcheck disable=SC2329 # Invoked indirectly by platform adapters.
    dot_hook_platform_match() { [[ "$1" == android ]]; }
    PREFIX="$TEST_HOME/termux-prefix"
    mkdir -p "$PREFIX/etc/ssh/sshd_config.d"
    printf 'Port 8022\n' >"$PREFIX/etc/ssh/sshd_config"
    _sshd_config_root
    # shellcheck disable=SC2329 # Invoked indirectly by ownership adapters.
    chown() {
      printf 'unexpected-chown\n'
      return 1
    }
    _sshd_set_owner "$PREFIX/etc/ssh/sshd_config" || printf 'owner-failed\n'
    _sshd_mark_pending "$PREFIX/etc/ssh/pending" || printf 'pending-failed\n'
    [[ -O "$PREFIX/etc/ssh/pending" ]] || printf 'pending-owner-failed\n'
    mode=$(stat -c '%a' "$PREFIX/etc/ssh/pending" 2>/dev/null ||
      stat -f '%Lp' "$PREFIX/etc/ssh/pending")
    [[ "$mode" == 600 ]] || printf 'pending-mode-failed\n'
    ln -s sshd_config "$PREFIX/etc/ssh/.60-termnav-relay.reload-pending"
    _sshd_is_termux && printf 'pending-symlink-accepted\n'
    rm "$PREFIX/etc/ssh/.60-termnav-relay.reload-pending"
    ln -s ../sshd_config "$PREFIX/etc/ssh/sshd_config.d/60-termnav-relay.conf"
    _sshd_is_termux && printf 'fragment-symlink-accepted\n'
    rm "$PREFIX/etc/ssh/sshd_config.d/60-termnav-relay.conf"
    mv "$PREFIX/etc/ssh" "$PREFIX/etc/real-ssh"
    ln -s real-ssh "$PREFIX/etc/ssh"
    _sshd_is_termux && printf 'symlink-accepted\n'
    rm "$PREFIX/etc/ssh"
    mv "$PREFIX/etc/real-ssh" "$PREFIX/etc/ssh"
    PREFIX=/usr
    _sshd_is_termux && printf 'foreign-root-accepted\n'
    PREFIX=relative
    _sshd_is_termux && printf 'relative-accepted\n'
    PREFIX=/
    _sshd_is_termux && printf 'root-accepted\n'
    unset PREFIX
    _sshd_is_termux && printf 'empty-accepted\n'
    true
  )
  _assert_eq "sshd hook: Termux uses prefix root and current ownership only" \
    "$TEST_HOME/termux-prefix/etc/ssh" "$sshd_termux_adapters"

  rm -f "$SSHD_DEST"
  printf 'AcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  SSHD_TEST_UID=1000 SSHD_ANDROID_STATUS=0
  PREFIX="$TEST_HOME/termux-prefix"
  export PREFIX
  mkdir -p "$PREFIX/var/service/sshd/supervise"
  printf '%s\n' "$$" >"$PREFIX/var/service/sshd/supervise/pid"
  # A caller's SVDIR cannot redirect a signal to an unrelated supervisor.
  SVDIR="$TEST_HOME/unrelated-services"
  export SVDIR
  # shellcheck disable=SC2329 # Invoked indirectly by the reload adapter.
  sv() {
    printf 'sv:%s\n' "$*" >>"$SSHD_LOG"
    return "${SSHD_RELOAD_STATUS:-0}"
  }
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_file_exists "sshd hook: non-root Termux installs fragment" "$SSHD_DEST"
  _assert_contains "sshd hook: Termux HUP uses canonical prefix service" \
    "sv:hup $PREFIX/var/service/sshd" "$(cat "$SSHD_LOG")"
  _assert_not_contains "sshd hook: Termux never probes host service managers" \
    'systemctl:' "$(cat "$SSHD_LOG")"

  printf '# changed\nAcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  printf '0\n' >"$PREFIX/var/service/sshd/supervise/pid"
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_not_contains "sshd hook: stopped Termux service receives no signal" \
    'sv:' "$(cat "$SSHD_LOG")"
  _assert_file_missing "sshd hook: stopped Termux service leaves no pending reload" "$SSHD_PENDING"

  printf '# changed again\nAcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  printf 'not-a-pid\n' >"$PREFIX/var/service/sshd/supervise/pid"
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_not_contains "sshd hook: malformed supervisor PID cannot signal" \
    'sv:' "$(cat "$SSHD_LOG")"
  _assert_file_exists "sshd hook: malformed supervisor PID leaves activation pending" "$SSHD_PENDING"
  rm -f "$PREFIX/var/service/sshd/supervise/pid"
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_not_contains "sshd hook: missing Termux PID receives no signal" \
    'sv:' "$(cat "$SSHD_LOG")"
  _assert_file_missing "sshd hook: missing Termux PID leaves no pending activation" "$SSHD_PENDING"

  printf '# retry\nAcceptEnv TERMNAV_PARENT_RELAY\n' >"$SSHD_SOURCE"
  printf '%s\n' "$$" >"$PREFIX/var/service/sshd/supervise/pid"
  SSHD_RELOAD_STATUS=1
  sshd_termux_status=0
  _run_sshd_merge >/dev/null 2>&1 || sshd_termux_status=$?
  _assert_exit "sshd hook: Termux HUP failure propagates" 1 "$sshd_termux_status"
  _assert_file_exists "sshd hook: Termux HUP failure records pending activation" "$SSHD_PENDING"
  SSHD_RELOAD_STATUS=0
  : >"$SSHD_LOG"
  _run_sshd_merge >/dev/null 2>&1
  _assert_contains "sshd hook: Termux unchanged pending fragment retries HUP" \
    "sv:hup $PREFIX/var/service/sshd" "$(cat "$SSHD_LOG")"
  _assert_file_missing "sshd hook: Termux retry clears pending activation" "$SSHD_PENDING"
  unset SSHD_TEST_UID SSHD_ANDROID_STATUS
  if [[ "$sshd_had_prefix" == x ]]; then
    export PREFIX=$sshd_saved_prefix
  else
    unset PREFIX
  fi
  if [[ "$sshd_had_svdir" == x ]]; then
    export SVDIR=$sshd_saved_svdir
  else
    unset SVDIR
  fi
  unset -f sv _sshd_can_manage _sshd_is_termux

  eval "$sshd_tool_present_impl"
  unset SSHD_READY_STATUS SSHD_VALIDATE_STATUS SSHD_SERVICE_STATUS SSH_SERVICE_STATUS
  unset SSHD_SYSV_STATUS SSH_SYSV_STATUS SSHD_LAUNCHD_STATUS SSHD_TERMNAV_STATUS
  unset SSHD_TOOL_STATUS
  unset SSHD_RELOAD_STATUS SSHD_EFFECTIVE_KEY SSHD_LOG
  unset -f sshd systemctl service launchctl _run_sshd_merge _sshd_effective_uid \
    _sshd_config_root _sshd_ready _sshd_set_owner _sshd_fragment_source \
    _sshd_validate _sshd_reload _sshd_install _sshd_fragment_allowed \
    _sshd_mark_pending _sshd_guard_case merge

  echo ""
  echo "=== SSH config merge hook ==="

  SSH_DIR="$TEST_HOME/.ssh"
  SSH_CONFIG="$SSH_DIR/config"
  rm -rf "$SSH_DIR"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"

  # Source the SSH merge hook so we can call merge() directly.
  _SSH_HOOK="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/ssh.sh"

  _run_ssh_merge() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$_SSH_HOOK"
    merge
  }

  # No ssh-config files → no-op
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"
  _run_ssh_merge 2>/dev/null
  if [[ ! -f "$SSH_CONFIG" ]]; then
    _pass "ssh hook: no source files → no config"
  else
    _fail "ssh hook: no source files → no config"
  fi
  mkdir -p "$SSH_DIR"
  cat >"$SSH_CONFIG" <<'EXISTING'
Host manual-only
  HostName manual.example.com

# dot-managed:ssh:ssh-config begin
# DO NOT EDIT: changes will be overwritten by dot update
# source: /old/ssh-config
Host stale-managed
  HostName stale.example.com
# dot-managed:ssh:ssh-config end
EXISTING
  ssh_real_cat=$(type -P cat)
  ssh_cat_bin=$(_mock_bin)
  cat >"$ssh_cat_bin/cat" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == -s ]]; then
  exit 64
fi
exec "$DOT_TEST_REAL_CAT" "$@"
SH
  chmod +x "$ssh_cat_bin/cat"
  DOT_TEST_REAL_CAT=$ssh_real_cat PATH="$ssh_cat_bin:$PATH" \
    _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook no source: preserves manual entries" "Host manual-only" "$ssh_content"
  _assert_not_contains "ssh hook no source: prunes stale managed entries" "stale-managed" "$ssh_content"

  # Single source file → creates marked block
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh_config" <<'SSH'
# Header comment
# Another comment

Host testhost
  HostName test.example.com
  User testuser
SSH
  _run_ssh_merge 2>/dev/null
  _assert_file_exists "ssh hook: config created" "$SSH_CONFIG"
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook: begin marker" "dot-managed:ssh:10-primary.ssh_config begin" "$ssh_content"
  _assert_contains "ssh hook: end marker" "dot-managed:ssh:10-primary.ssh_config end" "$ssh_content"
  _assert_contains "ssh hook: host present" "Host testhost" "$ssh_content"
  _assert_contains "ssh hook: options present" "HostName test.example.com" "$ssh_content"
  _assert_contains "ssh hook: source comments preserved" "Header comment" "$ssh_content"

  # Idempotent — running again doesn't change output
  cp "$SSH_CONFIG" "$SSH_CONFIG.prev"
  _run_ssh_merge 2>/dev/null
  if _test_files_equal "$SSH_CONFIG.prev" "$SSH_CONFIG"; then
    _pass "ssh hook: idempotent"
  else
    _fail "ssh hook: idempotent"
  fi
  rm -f "$SSH_CONFIG.prev"

  # Updated source → block content updated
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh_config" <<'SSH'
Host testhost
  HostName changed.example.com
  User newuser
SSH
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook: updated hostname" "changed.example.com" "$ssh_content"
  _assert_not_contains "ssh hook: old hostname gone" "test.example.com" "$ssh_content"

  # Two source files → two separate marked blocks
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-personal.ssh-config" <<'SSH'
Host personal
  HostName personal.example.com
  User me
SSH
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh_config"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-extra.ssh-config" <<'SSH'
Host extra
  HostName extra.example.com
  User extrauser
SSH
  rm -f "$SSH_CONFIG"
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook multi: personal begin" "dot-managed:ssh:10-personal.ssh-config begin" "$ssh_content"
  _assert_contains "ssh hook multi: personal end" "dot-managed:ssh:10-personal.ssh-config end" "$ssh_content"
  _assert_contains "ssh hook multi: extra begin" "dot-managed:ssh:20-extra.ssh-config begin" "$ssh_content"
  _assert_contains "ssh hook multi: extra end" "dot-managed:ssh:20-extra.ssh-config end" "$ssh_content"
  _assert_contains "ssh hook multi: personal host" "Host personal" "$ssh_content"
  _assert_contains "ssh hook multi: extra host" "Host extra" "$ssh_content"
  _assert_eq "ssh hook: fragments keep their order" "personal extra" \
    "$(awk '$1 == "Host" { printf "%s%s", s, $2; s = " " }' "$SSH_CONFIG")"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-extra.ssh-config"

  # Source migration: replacing one family source with another should remove the
  # old managed block, not leave duplicate generated host definitions behind.
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-personal.ssh-config"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/50-personal.ssh-config" <<'SSH'
Host migrated-personal
  HostName migrated.example.com
SSH
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_not_contains "ssh hook migration: old source marker pruned" \
    "dot-managed:ssh:10-personal.ssh-config begin" "$ssh_content"
  _assert_contains "ssh hook migration: new source marker present" \
    "dot-managed:ssh:50-personal.ssh-config begin" "$ssh_content"
  _assert_contains "ssh hook migration: new host present" "Host migrated-personal" "$ssh_content"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/50-personal.ssh-config"

  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/60-env.replace"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/60-env.replace/80-host.ssh-config" <<'SSH'
Host replace-winner
  HostName replace.example.com
SSH
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/60-env.replace/90-README" <<'TXT'
This visible documentation file must not win the SSH replace group.
TXT
  rm -f "$SSH_CONFIG"
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook replace: typed lower-priority fragment wins over README" \
    "Host replace-winner" "$ssh_content"
  _assert_not_contains "ssh hook replace: README not installed" \
    "visible documentation file" "$ssh_content"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/60-env.replace"

  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host restored
  HostName restored.example.com
SSH

  # Hand-managed entries preserved above marked blocks
  cat >"$SSH_CONFIG" <<'EXISTING'
Host mymanual
  HostName manual.example.com
  User manual
EXISTING
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook preserve: manual host kept" "Host mymanual" "$ssh_content"
  _assert_contains "ssh hook preserve: managed blocks present" "dot-managed:ssh" "$ssh_content"

  {
    printf 'Include ~/.ssh/own.d/*\n\n'
    cat "$SSH_CONFIG"
  } >"$SSH_CONFIG.n"
  mv "$SSH_CONFIG.n" "$SSH_CONFIG"
  printf 'Host restored2\n' >>"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config"
  _run_ssh_merge 2>/dev/null
  _assert_eq "ssh hook: keeps the owner's Include first" 'Include ~/.ssh/own.d/*' "$(head -n 1 "$SSH_CONFIG")"

  # Hand-managed entries come first (can override managed hosts)
  first_host=$(grep -m1 '^Host ' "$SSH_CONFIG")
  _assert_contains "ssh hook order: hand-managed first" "mymanual" "$first_host"

  # Permissions are 600
  perms=$(stat -c '%a' "$SSH_CONFIG" 2>/dev/null || stat -f '%Lp' "$SSH_CONFIG" 2>/dev/null)
  _assert_eq "ssh hook: config is 600" "600" "$perms"

  # Inline comments preserved (not stripped as header)
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host commented
  HostName commented.example.com
  #RemoteCommand /bin/bash
  User test
SSH
  rm -f "$SSH_CONFIG"
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook: inline comment preserved" "#RemoteCommand" "$ssh_content"

  # No blank-line accumulation across repeated merges
  cat >"$SSH_CONFIG" <<'EXISTING'
Host stable
  HostName stable.example.com
  User user
EXISTING
  for _i in 1 2 3 4 5; do
    _run_ssh_merge 2>/dev/null
  done
  # Count max consecutive blank lines
  max_consecutive=$(awk '/^$/{c++;next}{if(c>m)m=c;c=0}END{if(c>m)m=c;print m}' "$SSH_CONFIG")
  if [[ "$max_consecutive" -le 2 ]]; then
    _pass "ssh hook: no blank-line accumulation (max $max_consecutive consecutive)"
  else
    _fail "ssh hook: no blank-line accumulation (max $max_consecutive consecutive, expected ≤2)"
  fi

  # A managed block that lost its end line swallows the owner's hosts below it
  # when it is stripped, so the hook must leave the file alone and fail.
  # Args: $1 = case label; stdin = damaged config
  _assert_ssh_damaged_block_kept() {
    local status=0 output before
    cat >"$SSH_CONFIG"
    before=$(cat "$SSH_CONFIG")
    output=$(_run_ssh_merge 2>&1) || status=$?
    _assert_exit "ssh hook damaged block: $1 fails the hook" 1 "$status"
    _assert_contains "ssh hook damaged block: $1 is reported" \
      "without its end line" "$output"
    _assert_file_content "ssh hook damaged block: $1 keeps the file" \
      "$before" "$SSH_CONFIG"
  }
  _assert_ssh_damaged_block_kept "lost end line" <<'EXISTING'
# dot-managed:ssh:10-primary.ssh-config begin
Host commented
  HostName commented.example.com

Host mine
  User keepme
EXISTING
  _assert_ssh_damaged_block_kept "lost end line after a CRLF begin line" <<<$'# dot-managed:ssh:10-primary.ssh-config begin\r\nHost mine\r\n  User keepme\r'
  for ssh_end_suffix in ' ' $'\r'; do
    _assert_ssh_damaged_block_kept "end line with a trailing $(printf '%q' "$ssh_end_suffix")" <<EXISTING
# dot-managed:ssh:10-primary.ssh-config begin
Host commented
# dot-managed:ssh:10-primary.ssh-config end$ssh_end_suffix
Host mine
  User keepme
EXISTING
  done
  _assert_ssh_damaged_block_kept "indented end line" <<'EXISTING'
# dot-managed:ssh:10-primary.ssh-config begin
Host commented
  # dot-managed:ssh:10-primary.ssh-config end
Host mine
  User keepme
EXISTING
  _assert_ssh_damaged_block_kept "lost end line before another block" <<'EXISTING'
# dot-managed:ssh:05-old.ssh-config begin
Host old
  HostName old.example.com

Host mine
  User keepme

# dot-managed:ssh:10-primary.ssh-config begin
Host commented
  HostName commented.example.com
# dot-managed:ssh:10-primary.ssh-config end
EXISTING
  _assert_ssh_damaged_block_kept "lost end and next begin line" <<'EXISTING'
# dot-managed:ssh:05-old.ssh-config begin
Host old
  HostName old.example.com

Host mine
  User keepme

Host commented
  HostName commented.example.com
# dot-managed:ssh:10-primary.ssh-config end
EXISTING
  _assert_ssh_damaged_block_kept "lost end line of an overlay alias" <<'EXISTING'
# dot-managed:overlay-ssh:private begin
Host alias
  HostName alias.example.com

Host mine
  User keepme
EXISTING
  # A comment that quotes a marker is no block: it costs nothing and stops nothing.
  cat >"$SSH_CONFIG" <<'EXISTING'
# "# dot-managed:ssh:10-primary.ssh-config begin" starts the generated hosts
Host mine
  User keepme
EXISTING
  ssh_status=0
  _run_ssh_merge 2>/dev/null || ssh_status=$?
  _assert_exit "ssh hook quoted marker: the hook succeeds" 0 "$ssh_status"
  _assert_contains "ssh hook quoted marker: keeps the hosts below" "User keepme" "$(cat "$SSH_CONFIG")"
  # A source that cannot be read must not pass for one without hosts, or the
  # merge would remove the hosts it owns.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-hidden.ssh-config" <<'SSH'
Host hidden
  HostName hidden.example.com
SSH
  rm -f "$SSH_CONFIG"
  _run_ssh_merge 2>/dev/null
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook unreadable source: hosts are installed first" \
    "Host hidden" "$ssh_content"
  if _test_make_unreadable "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-hidden.ssh-config"; then
    ssh_status=0
    _run_ssh_merge 2>/dev/null || ssh_status=$?
    _assert_exit "ssh hook unreadable source: fails the hook" 1 "$ssh_status"
    _assert_file_content "ssh hook unreadable source: keeps its hosts" \
      "$ssh_content" "$SSH_CONFIG"
  else
    echo "  SKIP: unreadable SSH source (this account reads every file)"
  fi
  # Nor may a link to nothing, or a folder that cannot be listed.
  ssh_hidden=$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-hidden.ssh-config
  rm -f "$ssh_hidden"
  ln -s "$TEST_HOME/gone.ssh-config" "$ssh_hidden"
  ssh_status=0
  ssh_output=$(_run_ssh_merge 2>&1) || ssh_status=$?
  _assert_exit "ssh hook source without its file: fails the hook" 1 "$ssh_status"
  _assert_contains "ssh hook source without its file: is named" \
    "link to nothing: $ssh_hidden" "$ssh_output"
  _assert_file_content "ssh hook source without its file: keeps its hosts" \
    "$ssh_content" "$SSH_CONFIG"
  rm -f "$ssh_hidden"
  ln -s "$TEST_HOME/gone" "${ssh_hidden%/*}/30-group.replace"
  ssh_status=0
  _run_ssh_merge 2>/dev/null || ssh_status=$?
  rm -f "${ssh_hidden%/*}/30-group.replace"
  _assert_exit "ssh hook group without its folder: fails the hook" 1 "$ssh_status"
  mkdir "${ssh_hidden%/*}/30-group.replace"
  if _test_make_unreadable "${ssh_hidden%/*}/30-group.replace"; then
    ssh_status=0
    _run_ssh_merge 2>/dev/null || ssh_status=$?
    _assert_exit "ssh hook unreadable group: fails the hook" 1 "$ssh_status"
  fi
  chmod 700 "${ssh_hidden%/*}/30-group.replace"
  rmdir "${ssh_hidden%/*}/30-group.replace"
  _assert_file_content "ssh hook group that is gone: keeps its hosts" \
    "$ssh_content" "$SSH_CONFIG"
  # The same one and two levels up.
  mv "${ssh_hidden%/*}" "$TEST_HOME/config.d.saved"
  ln -s "$TEST_HOME/gone" "${ssh_hidden%/*}"
  ssh_status=0
  _run_ssh_merge 2>/dev/null || ssh_status=$?
  _assert_exit "ssh hook link without its folder: fails the hook" 1 "$ssh_status"
  rm -f "${ssh_hidden%/*}"
  mv "$TEST_HOME/config.d.saved" "${ssh_hidden%/*}"
  ssh_parent=$TEST_HOME/.config/dot/merge-hooks.d/ssh
  if _test_make_unreadable "$ssh_parent"; then
    ssh_status=0
    _run_ssh_merge 2>/dev/null || ssh_status=$?
    _assert_exit "ssh hook unreadable parent folder: fails the hook" 1 "$ssh_status"
  fi
  chmod 700 "$ssh_parent"
  _assert_file_content "ssh hook folder that is gone: keeps its hosts" \
    "$ssh_content" "$SSH_CONFIG"
  if _test_make_unreadable "${ssh_hidden%/*}"; then
    ssh_status=0
    ssh_output=$(_run_ssh_merge 2>&1) || ssh_status=$?
    _assert_exit "ssh hook unreadable folder: fails the hook" 1 "$ssh_status"
    _assert_contains "ssh hook unreadable folder: is named" \
      "cannot be read: ${ssh_hidden%/*}" "$ssh_output"
    _assert_file_content "ssh hook unreadable folder: keeps its hosts" \
      "$ssh_content" "$SSH_CONFIG"
  else
    echo "  SKIP: unreadable SSH folder (this account reads every folder)"
  fi
  chmod 700 "${ssh_hidden%/*}"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/20-hidden.ssh-config"

  # Without any source the hook only prunes, which strips the same way.
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config"
  _assert_ssh_damaged_block_kept "lost end line with no source left" <<'EXISTING'
# dot-managed:ssh:10-primary.ssh-config begin
Host commented
  HostName commented.example.com

Host mine
  User keepme
EXISTING
  unset -f _assert_ssh_damaged_block_kept

  # Clean up
  rm -rf "$SSH_DIR"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"

  echo ""
  echo "=== SSH config validation ==="

  SSH_DIR="$TEST_HOME/.ssh"
  SSH_CONFIG="$SSH_DIR/config"
  rm -rf "$SSH_DIR"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"

  if command -v ssh >/dev/null 2>&1; then
    # Invalid rendered output is rejected: the existing config stays
    # untouched and the hook fails.
    cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host badhost
  HostName bad.example.com
  BadDirective yes
SSH
    mkdir -p "$SSH_DIR"
    cat >"$SSH_CONFIG" <<'EXISTING'
Host manual-only
  HostName manual.example.com
EXISTING
    ssh_before=$(cat "$SSH_CONFIG")
    ssh_valid_status=0
    ssh_valid_output=$(_run_ssh_merge 2>&1) || ssh_valid_status=$?
    _assert_exit "ssh hook: invalid output fails the hook" \
      1 "$ssh_valid_status"
    _assert_contains "ssh hook: validation failure is reported" \
      "validation failed" "$ssh_valid_output"
    _assert_file_content "ssh hook: invalid output keeps existing config" \
      "$ssh_before" "$SSH_CONFIG"

    # Valid rendered output installs normally and reports success.
    cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host goodhost
  HostName good.example.com
  User gooduser
SSH
    rm -f "$SSH_CONFIG"
    ssh_valid_status=0
    _run_ssh_merge 2>/dev/null || ssh_valid_status=$?
    _assert_exit "ssh hook: valid output reports success" \
      0 "$ssh_valid_status"
    ssh_content=$(cat "$SSH_CONFIG")
    _assert_contains "ssh hook: valid output installs managed host" \
      "Host goodhost" "$ssh_content"
  else
    echo "  SKIP: SSH config validation against platform ssh (ssh unavailable)"
  fi

  # The hook honors the ssh exit code: a failing ssh rejects the output and
  # keeps the existing config, whatever the fragment contains.
  ssh_mock_bin=$(_mock_bin)
  cat >"$ssh_mock_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$ssh_mock_bin/ssh"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host mockhost
  HostName mock.example.com
SSH
  mkdir -p "$SSH_DIR"
  cat >"$SSH_CONFIG" <<'EXISTING'
Host manual-only
  HostName manual.example.com
EXISTING
  ssh_before=$(cat "$SSH_CONFIG")
  ssh_valid_status=0
  ssh_valid_output=$(PATH="$ssh_mock_bin:$PATH" _run_ssh_merge 2>&1) || ssh_valid_status=$?
  _assert_exit "ssh hook: ssh rejection fails the hook" \
    1 "$ssh_valid_status"
  _assert_contains "ssh hook: ssh rejection is reported" \
    "validation failed" "$ssh_valid_output"
  _assert_file_content "ssh hook: ssh rejection keeps existing config" \
    "$ssh_before" "$SSH_CONFIG"

  # The hook honors the ssh exit code: an accepting ssh installs the output.
  cat >"$ssh_mock_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$ssh_mock_bin/ssh"
  rm -f "$SSH_CONFIG"
  ssh_valid_status=0
  PATH="$ssh_mock_bin:$PATH" _run_ssh_merge 2>/dev/null || ssh_valid_status=$?
  _assert_exit "ssh hook: ssh acceptance reports success" \
    0 "$ssh_valid_status"
  ssh_content=$(cat "$SSH_CONFIG")
  _assert_contains "ssh hook: ssh acceptance installs managed host" \
    "Host mockhost" "$ssh_content"

  # An edit saved while the merge runs survives: the next update merges it.
  # The validation step stands in for the moment between read and install.
  cat >"$ssh_mock_bin/ssh" <<'SH'
#!/usr/bin/env bash
printf '\nHost saved-meanwhile\n  User keepme\n' >>"$DOT_TEST_SSH_CONFIG"
SH
  ssh_before=$(cat "$SSH_CONFIG")
  for ssh_race in converged changed created; do
    printf '%s\n' "$ssh_before" >"$SSH_CONFIG"
    ssh_race_expected=1
    case $ssh_race in
      # Nothing to change, so nothing to report either.
      converged) ssh_race_expected=0 ;;
      changed) printf 'Host manual-only\n' >"$SSH_CONFIG" ;;
      created) rm -f "$SSH_CONFIG" ;;
    esac
    ssh_expected=$(
      [[ ! -f $SSH_CONFIG ]] || cat "$SSH_CONFIG"
      printf '\nHost saved-meanwhile\n  User keepme\n'
    )
    ssh_valid_status=0
    DOT_TEST_SSH_CONFIG=$SSH_CONFIG PATH="$ssh_mock_bin:$PATH" \
      _run_ssh_merge >/dev/null 2>&1 || ssh_valid_status=$?
    _assert_exit "ssh hook: edit during a merge ($ssh_race) reports a lost race only" \
      "$ssh_race_expected" "$ssh_valid_status"
    _assert_file_content "ssh hook: edit during a merge ($ssh_race) survives" \
      "$ssh_expected" "$SSH_CONFIG"
    _assert_eq "ssh hook: edit during a merge ($ssh_race) leaves no staging file" \
      "" "$(compgen -G "$SSH_DIR/*.tmp.*")"
  done
  cat >"$ssh_mock_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH

  # A write in place would leave half a file on a full disk.
  printf 'Host mine\n' >"$SSH_CONFIG"
  _ssh_inode() { stat -c '%i' "$SSH_CONFIG" 2>/dev/null || stat -f '%i' "$SSH_CONFIG"; }
  ssh_inode=$(_ssh_inode)
  PATH="$ssh_mock_bin:$PATH" _run_ssh_merge 2>/dev/null
  _assert_contains "ssh hook: the config was written" "dot-managed:ssh:" "$(cat "$SSH_CONFIG")"
  if [[ $(_ssh_inode) != "$ssh_inode" ]]; then
    _pass "ssh hook: replaces the config, never rewrites it in place"
  else
    _fail "ssh hook: replaces the config, never rewrites it in place"
  fi
  # Install failure keeps the existing destination untouched, reports the
  # failure, and leaves no staging file behind. A symlinked destination
  # deterministically rejects the atomic install.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d/10-primary.ssh-config" <<'SSH'
Host mockhost
  HostName mock.example.com
SSH
  mkdir -p "$SSH_DIR"
  cat >"$SSH_DIR/config.target" <<'EXISTING'
Host manual-only
  HostName manual.example.com
EXISTING
  ln -sf "$SSH_DIR/config.target" "$SSH_CONFIG"
  ssh_before=$(cat "$SSH_DIR/config.target")
  ssh_valid_status=0
  ssh_valid_output=$(PATH="$ssh_mock_bin:$PATH" _run_ssh_merge 2>&1) || ssh_valid_status=$?
  _assert_exit "ssh hook: install failure fails the hook" \
    1 "$ssh_valid_status"
  _assert_contains "ssh hook: install failure is reported" \
    "cannot install" "$ssh_valid_output"
  _assert_file_content "ssh hook: install failure keeps existing config" \
    "$ssh_before" "$SSH_DIR/config.target"
  if [[ -L "$SSH_CONFIG" ]]; then
    _pass "ssh hook: install failure preserves destination symlink"
  else
    _fail "ssh hook: install failure preserves destination symlink"
  fi
  ssh_staging_left=0
  for ssh_leftover in "$SSH_DIR"/config.tmp.*; do
    [[ -e "$ssh_leftover" ]] || continue
    ssh_staging_left=1
  done
  _assert_eq "ssh hook: install failure leaves no staging file" \
    "0" "$ssh_staging_left"

  rm -rf "$SSH_DIR"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ssh/config.d"

  echo ""
  echo "=== Global ignore merge hook ==="

  IGNORE_FILE="$TEST_HOME/.ignore"
  rm -f "$IGNORE_FILE"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d"
  _IGNORE_HOOK="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/ignore.sh"

  _run_ignore_merge() {
    unset -f merge _ignore_sources 2>/dev/null
    # shellcheck source=/dev/null
    . "$_IGNORE_HOOK"
    merge
  }

  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d/10-patterns" <<'EOF'
.cache/
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d/80-work" <<'EOF'
build-output/
EOF
  _run_ignore_merge 2>/dev/null
  _assert_file_exists "ignore hook: output created" "$IGNORE_FILE"
  ignore_content=$(cat "$IGNORE_FILE")
  _assert_contains "ignore hook: base source marker" \
    "dot-managed:ignore:10-patterns begin" "$ignore_content"
  _assert_contains "ignore hook: prefixed source marker" \
    "dot-managed:ignore:80-work begin" "$ignore_content"
  _assert_contains "ignore hook: base pattern merged" \
    ".cache/" "$ignore_content"
  _assert_contains "ignore hook: prefixed pattern merged" \
    "build-output/" "$ignore_content"

  printf 'owner-pattern/\n%s\n' "$ignore_content" | sed 's|^.cache/$|old/|' >"$IGNORE_FILE"
  _run_ignore_merge 2>/dev/null
  _assert_file_content "ignore hook: keeps the owner's patterns" $'owner-pattern/\n\n'"$ignore_content" "$IGNORE_FILE"
  printf '%s\n' "$ignore_content" >"$IGNORE_FILE"
  # A source that cannot be read must not pass for an empty one.
  if _test_make_unreadable "$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d/80-work"; then
    ignore_status=0
    _run_ignore_merge 2>/dev/null || ignore_status=$?
    _assert_exit "ignore hook: an unreadable source fails the hook" 1 "$ignore_status"
    _assert_file_content "ignore hook: an unreadable source keeps its patterns" \
      "$ignore_content" "$IGNORE_FILE"
    chmod 600 "$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d/80-work"
  else
    echo "  SKIP: unreadable ignore source (this account reads every file)"
  fi

  # Without its end line the last block would take the owner's own patterns
  # below it along.
  # An end line with a trailing blank is no end line for the stripper.
  for ignore_damage in lost blank; do
    case $ignore_damage in
      lost) ignore_damaged=$(grep -v 'dot-managed:ignore:80-work end' <<<"$ignore_content") ;;
      blank) ignore_damaged=${ignore_content/80-work end/80-work end } ;;
    esac
    ignore_damaged+=$'\nkeepme/'
    printf '%s\n' "$ignore_damaged" >"$IGNORE_FILE"
    ignore_status=0
    ignore_output=$(_run_ignore_merge 2>&1) || ignore_status=$?
    _assert_exit "ignore hook: a block without its end line fails the hook ($ignore_damage)" \
      1 "$ignore_status"
    _assert_contains "ignore hook: a block without its end line is reported ($ignore_damage)" \
      "without its end line" "$ignore_output"
    _assert_file_content "ignore hook: a block without its end line keeps the file ($ignore_damage)" \
      "$ignore_damaged" "$IGNORE_FILE"
  done
  rm -f "$IGNORE_FILE"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/ignore/ignore.d"

  echo "=== Grok installer block merge hook ==="

  _GROK_RC_HOOK="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/grok-rc.sh"
  _run_grok_rc_merge() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$_GROK_RC_HOOK"
    merge
  }
  grok_rc_backup=$(_tmpdir)
  for grok_rc_name in .zshrc .bashrc; do
    if [[ -e $TEST_HOME/$grok_rc_name || -L $TEST_HOME/$grok_rc_name ]]; then
      mv "$TEST_HOME/$grok_rc_name" "$grok_rc_backup/$grok_rc_name"
    fi
  done
  printf '%s\n' '# thin zsh loader' >"$TEST_HOME/.zshrc.thin"
  printf '%s\n' '# thin bash loader' >"$TEST_HOME/.bashrc.thin"
  # shellcheck disable=SC2016 # The vendor block keeps a literal HOME.
  {
    cat "$TEST_HOME/.zshrc.thin"
    printf '%s\n' '' '# >>> grok installer >>>' \
      'export PATH="$HOME/.grok/bin:$PATH"' '# <<< grok installer <<<'
  } >"$TEST_HOME/.zshrc"
  # shellcheck disable=SC2016 # The vendor block keeps a literal HOME.
  {
    cat "$TEST_HOME/.bashrc.thin"
    printf '%s\n' '' '# >>> grok installer >>>' \
      'export PATH="$HOME/.grok/bin:$PATH"' '# <<< grok installer <<<'
  } >"$TEST_HOME/.bashrc"
  chmod 644 "$TEST_HOME/.zshrc" "$TEST_HOME/.bashrc"
  grok_rc_status=0
  _run_grok_rc_merge >/dev/null 2>&1 || grok_rc_status=$?
  _assert_exit "grok-rc hook: strip succeeds" 0 "$grok_rc_status"
  _assert_eq "grok-rc hook: restores the thin zshrc" \
    "$(cat "$TEST_HOME/.zshrc.thin")" "$(cat "$TEST_HOME/.zshrc")"
  _assert_eq "grok-rc hook: restores the thin bashrc" \
    "$(cat "$TEST_HOME/.bashrc.thin")" "$(cat "$TEST_HOME/.bashrc")"
  _assert_eq "grok-rc hook: keeps the loader's permissions" \
    "644" "$(stat -c '%a' "$TEST_HOME/.zshrc" 2>/dev/null || stat -f '%Lp' "$TEST_HOME/.zshrc")"

  grok_rc_inode=$(ls -i "$TEST_HOME/.zshrc")
  grok_rc_status=0
  _run_grok_rc_merge >/dev/null 2>&1 || grok_rc_status=$?
  _assert_exit "grok-rc hook: clean loaders succeed" 0 "$grok_rc_status"
  _assert_eq "grok-rc hook: clean loaders are not rewritten" \
    "$grok_rc_inode" "$(ls -i "$TEST_HOME/.zshrc")"

  # A loader that changes between read and publish (an edit landing just
  # before the conditional publish) is left for the next update instead of
  # being overwritten, without failing the update.
  printf '%s\n' '' '# >>> grok installer >>>' '# <<< grok installer <<<' \
    >>"$TEST_HOME/.zshrc"
  grok_rc_status=0
  grok_rc_err=$(
    # shellcheck disable=SC2329 # Replaces the API helper for this run only.
    dot_commit_tmp_if_generation() {
      printf '%s\n' '# concurrent edit' >>"$TEST_HOME/.zshrc"
      return 1
    }
    _run_grok_rc_merge 2>&1 >/dev/null
  ) || grok_rc_status=$?
  _assert_exit "grok-rc hook: a lost race does not fail the update" 0 "$grok_rc_status"
  _assert_contains "grok-rc hook: a lost race warns" "retrying next update" "$grok_rc_err"
  _assert_contains "grok-rc hook: a lost race keeps the concurrent edit" \
    "# concurrent edit" "$(cat "$TEST_HOME/.zshrc")"
  _assert_contains "grok-rc hook: a lost race leaves the block for next time" \
    "# >>> grok installer >>>" "$(cat "$TEST_HOME/.zshrc")"
  _assert_eq "grok-rc hook: a lost race leaves no temporary behind" "" \
    "$(find "$TEST_HOME" -maxdepth 1 -name '.zshrc.tmp.*')"

  # A publish that fails on an unchanged loader is a real failure.
  cp "$TEST_HOME/.zshrc" "$TEST_HOME/.zshrc.raced"
  grok_rc_status=0
  grok_rc_err=$(
    # shellcheck disable=SC2329 # Replaces the API helper for this run only.
    dot_commit_tmp_if_generation() { return 1; }
    _run_grok_rc_merge 2>&1 >/dev/null
  ) || grok_rc_status=$?
  _assert_exit "grok-rc hook: a failed publish fails the hook" 1 "$grok_rc_status"
  _assert_contains "grok-rc hook: a failed publish warns" "could not rewrite" "$grok_rc_err"
  _assert_eq "grok-rc hook: a failed publish leaves the loader alone" \
    "$(cat "$TEST_HOME/.zshrc.raced")" "$(cat "$TEST_HOME/.zshrc")"
  _assert_eq "grok-rc hook: a failed publish leaves no temporary behind" "" \
    "$(find "$TEST_HOME" -maxdepth 1 -name '.zshrc.tmp.*')"

  # An unterminated block would swallow everything after its start marker:
  # the hook refuses and leaves the loader for a human.
  printf '%s\n' '# thin bash loader' '# >>> grok installer >>>' 'export KEEP_ME=1' \
    >"$TEST_HOME/.bashrc"
  cp "$TEST_HOME/.bashrc" "$TEST_HOME/.bashrc.unterminated"
  # Park the zshrc from the cases above so only the bashrc is in play.
  mv "$TEST_HOME/.zshrc" "$TEST_HOME/.zshrc.parked"
  grok_rc_status=0
  grok_rc_err=$(_run_grok_rc_merge 2>&1 >/dev/null) || grok_rc_status=$?
  mv "$TEST_HOME/.zshrc.parked" "$TEST_HOME/.zshrc"
  _assert_exit "grok-rc hook: an unterminated block fails the hook" 1 "$grok_rc_status"
  _assert_contains "grok-rc hook: an unterminated block warns" "unterminated" "$grok_rc_err"
  _assert_eq "grok-rc hook: an unterminated block keeps the user's lines" \
    "$(cat "$TEST_HOME/.bashrc.unterminated")" "$(cat "$TEST_HOME/.bashrc")"
  cp "$TEST_HOME/.bashrc.thin" "$TEST_HOME/.bashrc"

  # Prose that merely mentions the installer is not a block.
  printf '%s\n' '# thin bash loader' '# the grok installer once lived here' \
    >"$TEST_HOME/.bashrc"
  grok_rc_inode=$(ls -i "$TEST_HOME/.bashrc")
  _run_grok_rc_merge >/dev/null 2>&1 || true
  _assert_eq "grok-rc hook: a marker-free mention is not rewritten" \
    "$grok_rc_inode" "$(ls -i "$TEST_HOME/.bashrc")"

  # Someone else's symlinked layout is never replaced with a regular file.
  printf '%s\n' '# linked loader' '' '# >>> grok installer >>>' \
    '# <<< grok installer <<<' >"$TEST_HOME/.zshrc"
  cp "$TEST_HOME/.zshrc" "$TEST_HOME/.zshrc.raced"
  mv "$TEST_HOME/.zshrc" "$TEST_HOME/.zshrc.target"
  ln -s "$TEST_HOME/.zshrc.target" "$TEST_HOME/.zshrc"
  _run_grok_rc_merge >/dev/null 2>&1 || true
  if [[ -L $TEST_HOME/.zshrc ]]; then
    _pass "grok-rc hook: a symlinked loader stays a symlink"
  else
    _fail "grok-rc hook: a symlinked loader stays a symlink"
  fi
  _assert_eq "grok-rc hook: a symlinked loader's target is untouched" \
    "$(cat "$TEST_HOME/.zshrc.raced")" "$(cat "$TEST_HOME/.zshrc.target")"

  rm -f "$TEST_HOME/.zshrc" "$TEST_HOME/.bashrc" "$TEST_HOME"/.zshrc.* "$TEST_HOME"/.bashrc.*
  for grok_rc_name in .zshrc .bashrc; do
    if [[ -e $grok_rc_backup/$grok_rc_name || -L $grok_rc_backup/$grok_rc_name ]]; then
      mv "$grok_rc_backup/$grok_rc_name" "$TEST_HOME/$grok_rc_name"
    fi
  done
  unset -f merge _run_grok_rc_merge 2>/dev/null

  echo "=== base merge hook ownership boundary ==="

  expected_base_hooks=$(printf '%s\n' \
    agent-rules cron gh-token github-transport grok-rc hc-restart hc-tui herdr ignore iterm2 karabiner ssh sshd terminal tmux wezterm | LC_ALL=C sort)
  actual_hooks=$(_dot_test_merge_hook_names "$REAL_HOME")
  _assert_eq "merge hooks: only base-owned hooks are present" \
    "$expected_base_hooks" "$actual_hooks"

  echo "=== base serial barriers trail the Configs stage ==="

  # The runner flushes the pending parallel batch at every serial barrier, so
  # a barrier sorted among ordinary hooks splits them into sequential batches.
  # Keep each base barrier after every ordinary base hook so those hooks run
  # as one batch before it. Base ships none today (the Codex trust barrier
  # is the dev overlay's), so this guards a future one. Order by the
  # runner's LC_ALL=C sort key: the basename without `.sh`, then without
  # `.serial`.
  base_hook_order=$(
    while IFS= read -r base_hook_file; do
      [[ -n $base_hook_file ]] || continue
      base_hook_key=${base_hook_file%.sh}
      printf '%s\t%s\n' "${base_hook_key%.serial}" "$base_hook_file"
    done <<<"$(_dot_test_merge_hook_files "$REAL_HOME")" | LC_ALL=C sort
  )
  seen_serial=0
  serial_order_ok=1
  while IFS=$'\t' read -r _ base_hook_file; do
    if [[ $base_hook_file == *.serial.sh ]]; then
      seen_serial=1
    elif ((seen_serial)); then
      serial_order_ok=0
    fi
  done <<<"$base_hook_order"
  _assert_eq "merge hooks: serial barriers sort after every ordinary base hook" \
    "1" "$serial_order_ok"
}
