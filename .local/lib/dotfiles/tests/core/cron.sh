# shellcheck shell=bash
# cron.sh - cron merge and filter coverage.

dot_core_test_cron() {
  echo ""
  echo "=== Cron file install ==="

  # Dot prunes orphaned Shdeps dependencies inside the cron update itself
  # (`dot update --cron` prunes by default), so the tracked entry must not
  # chain its own prune: `&&` would skip prune after any failing dependency,
  # and `;` would prune during a busy or partial update. Prune policy stays out
  # of the shared config so hosts on an older dot keep converging.
  _update_cron_line=$(grep -v '^#' "$REAL_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-update.cron")
  # shellcheck disable=SC2016 # Match the literal crontab text.
  _assert_eq "update cron: dot owns the prune" \
    '*/30 * * * * dot update --cron --force' \
    "$_update_cron_line"
  _assert_eq "update cron: prune policy stays out of the shared dot config" 0 \
    "$(awk -F= '$1 == "shdeps_prune" { count++ } END { print count + 0 }' \
      "$REAL_HOME/.config/dot/config")"

  # Source the cron merge hook so we can call merge() directly.
  _CRON_HOOK="$REAL_HOME/.local/lib/dotfiles/merge-hooks.d/cron.sh"

  _run_cron_merge() {
    unset -f merge 2>/dev/null
    # shellcheck source=/dev/null
    . "$_CRON_HOOK"
    merge
  }

  dot_fixture_mock_crontab
  # Every assertion must use the explicit test double. Minimal RPM-family
  # images install a real crontab, and accidentally consulting PATH would test
  # the container account instead of the isolated fixture.
  cron_path_bin=$(_mock_bin)
  cron_path_log=$(_tmpfile)
  cat >"$cron_path_bin/crontab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DOT_TEST_CRONTAB_PATH_LOG"
exit 99
SH
  chmod +x "$cron_path_bin/crontab"
  PATH="$cron_path_bin:$PATH"
  DOT_TEST_CRONTAB_PATH_LOG=$cron_path_log
  export PATH DOT_TEST_CRONTAB_PATH_LOG
  crontab() {
    "$DOT_TEST_CRONTAB" "$@"
  }
  mkdir -p \
    "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d" \
    "$TEST_HOME/.config/dot/merge-hooks.d/cron/path.d" \
    "$TEST_HOME/.local/bin"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/path.d/10-defaults.txt" <<'EOF'
$HOME/.local/bin
$HOME/bin
$HOME/.local/share/mise/shims
$HOME/.atuin/bin
$HOME/.cargo/bin
/opt/homebrew/bin
/opt/homebrew/sbin
/usr/local/bin
/usr/local/sbin
/usr/bin
/usr/sbin
/bin
/sbin
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/path.d/20-legacy.pathlist" <<'EOF'
/usr/bin
EOF

  # A crontab belongs to the account, not to an arbitrary HOME supplied by a
  # fixture, installer probe, or recovery command.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  : >"$MOCK_CRONTAB"
  non_account_output=$(
    DOT_TEST=0
    export DOT_TEST
    _run_cron_merge 2>&1
  )
  non_account_rc=$?
  _assert_exit "non-account HOME: merge skips account crontab" 0 "$non_account_rc"
  result=$(crontab -l 2>/dev/null)
  _assert_eq "non-account HOME: crontab remains unchanged" "" "$result"
  _assert_contains "non-account HOME: skip is reported" \
    "account home" "$non_account_output"
  : >"$MOCK_CRONTAB"

  missing_double_output=$(
    unset DOT_TEST_CRONTAB
    _run_cron_merge 2>&1
  )
  missing_double_rc=$?
  _assert_exit "test mode: missing crontab double skips merge" \
    0 "$missing_double_rc"
  result=$(crontab -l 2>/dev/null)
  _assert_eq "test mode: system crontab remains unreachable" "" "$result"
  _assert_contains "test mode: missing crontab double is reported" \
    "test crontab" "$missing_double_output"
  : >"$MOCK_CRONTAB"

  # No cron file → no-op
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_eq "no cron file: crontab empty" "" "$result"

  # Cron file with one entry → installed
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
# comment line
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "installs entry" "dot update --cron" "$result"
  _assert_contains "expands \$HOME" "$TEST_HOME" "$result"
  _assert_contains "injects PATH" "PATH=" "$result"
  _assert_contains "injects user bin before system bin" "PATH=$TEST_HOME/.local/bin" "$result"
  _assert_contains "has begin marker" "dot-managed-cron begin" "$result"
  _assert_contains "has end marker" "dot-managed-cron end" "$result"
  _assert_contains "preserves comments" "comment line" "$result"

  # A fragment that cannot be read must not pass for an empty one, or its jobs
  # or the PATH line would leave the crontab. A readable fragment after it must
  # not hide the failure.
  printf '%s\n' '0 4 * * * later-job' \
    >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/20-later.cron"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  for cron_layer in cron.d/10-base.cron path.d/10-defaults.txt; do
    cron_layer_file="$TEST_HOME/.config/dot/merge-hooks.d/cron/$cron_layer"
    if ! _test_make_unreadable "$cron_layer_file"; then
      echo "  SKIP: unreadable $cron_layer (this account reads every file)"
      continue
    fi
    cron_layer_rc=0
    cron_layer_output=$(_run_cron_merge 2>&1) || cron_layer_rc=$?
    chmod 644 "$cron_layer_file"
    _assert_exit "unreadable $cron_layer: the merge fails" 1 "$cron_layer_rc"
    _assert_contains "unreadable $cron_layer: the failure is reported" \
      "cannot be read" "$cron_layer_output"
    _assert_eq "unreadable $cron_layer: the crontab is unchanged" \
      "$result" "$(crontab -l 2>/dev/null)"
  done
  # Nor may a link to nothing, or a folder that cannot be listed.
  cron_layer=$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d
  rm -f "$cron_layer/20-later.cron"
  ln -s "$TEST_HOME/gone.cron" "$cron_layer/20-later.cron"
  cron_layer_rc=0
  cron_layer_output=$(_run_cron_merge 2>&1) || cron_layer_rc=$?
  rm -f "$cron_layer/20-later.cron"
  _assert_exit "fragment without its file: the merge fails" 1 "$cron_layer_rc"
  _assert_contains "fragment without its file: is named" \
    "link to nothing: $cron_layer/20-later.cron" "$cron_layer_output"
  _assert_eq "fragment without its file: the crontab is unchanged" \
    "$result" "$(crontab -l 2>/dev/null)"
  ln -s "$TEST_HOME/gone.txt" "$TEST_HOME/.config/dot/merge-hooks.d/cron/path.d/90-gone.txt"
  cron_layer_rc=0
  _run_cron_merge 2>/dev/null || cron_layer_rc=$?
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/path.d/90-gone.txt"
  _assert_exit "PATH list without its file: the merge fails" 1 "$cron_layer_rc"
  # A local fragment keeps the list from being empty.
  printf '%s\n' '0 5 * * * local-job' >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local"
  if _test_make_unreadable "$cron_layer"; then
    cron_layer_rc=0
    cron_layer_output=$(_run_cron_merge 2>&1) || cron_layer_rc=$?
    _assert_exit "unreadable cron.d: the merge fails" 1 "$cron_layer_rc"
    _assert_contains "unreadable cron.d: is named" \
      "cannot be read: $cron_layer" "$cron_layer_output"
    _assert_eq "unreadable cron.d: the crontab is unchanged" \
      "$result" "$(crontab -l 2>/dev/null)"
  else
    echo "  SKIP: unreadable cron.d (this account reads every folder)"
  fi
  chmod 700 "$cron_layer"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # Without the shared env loader, cron keeps its default shell. Earlier
  # shards in the same TEST_HOME may have installed a shell tree, so remove
  # it explicitly rather than assume a clean fixture.
  rm -rf "$TEST_HOME/.config/shell"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "no env loader: cron keeps its default shell" \
    "BASH_ENV=" "$result"

  # With the shared env loader present, the block sets SHELL and BASH_ENV so
  # every job loads env.d like agent and script shells (for PATH among
  # others) instead of running in cron's bare /bin/sh environment.
  mkdir -p "$TEST_HOME/.local/lib/dotfiles" "$TEST_HOME/.config/shell"
  cp -R "$REAL_HOME/.config/shell/." "$TEST_HOME/.config/shell/"
  cp "$REAL_HOME/.local/lib/dotfiles/shell-loader.sh" "$TEST_HOME/.local/lib/dotfiles/"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  cron_shell=$(printf '%s\n' "$result" | sed -n 's/^SHELL=//p')
  cron_bash_env=$(printf '%s\n' "$result" | sed -n 's/^BASH_ENV=//p')
  cron_job_path=$(printf '%s\n' "$result" | sed -n 's/^PATH=//p')
  _assert_eq "env loader: BASH_ENV is the shared non-interactive loader" \
    "$TEST_HOME/.config/shell/env-noninteractive.sh" "$cron_bash_env"
  case "$cron_shell" in
    /*bash) _pass "env loader: SHELL is an absolute bash" ;;
    *) _fail "env loader: SHELL is an absolute bash (got '$cron_shell')" ;;
  esac
  _assert_eq "env loader: variables precede the jobs" \
    "SHELL= BASH_ENV= PATH=" \
    "$(printf '%s\n' "$result" | grep -oE '^(SHELL|BASH_ENV|PATH)=' | tr '\n' ' ' | sed 's/ $//')"

  # Environment-only and job fragments use the same stanza layout. Keep
  # later assignments in place: earlier jobs must not inherit their values.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/00-env.cron" <<'EOF'
MAILTO=fixture@example.invalid
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/20-env.cron" <<'EOF'
MAILTO=later@example.invalid
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/30-filtered.cron" <<'EOF'
# filter: users=nonexistent-user-xyz
0 1 * * * ignored-job
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/40-editor.cron" <<'EOF'
# vim: set ft=crontab:
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "environment fragment has its own separated stanza" \
    "PATH=$cron_job_path"$'\n\n# source: 00-env.cron\nMAILTO=fixture@example.invalid' "$result"
  _assert_contains "job stanza follows environment stanza with one blank line" \
    $'MAILTO=fixture@example.invalid\n\n# source: 10-base.cron\n# comment line' "$result"
  _assert_contains "later assignment remains after the earlier job" \
    $'dot update --cron\n\n# source: 20-env.cron\nMAILTO=later@example.invalid' "$result"
  _assert_not_contains "filtered fragment has no source label" '30-filtered.cron' "$result"
  _assert_not_contains "editor-only fragment has no source label" \
    "40-editor.cron" "$result"
  _assert_not_contains "source labels omit the long absolute paths" \
    "# source: $TEST_HOME/" "$result"
  rm "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/00-env.cron" \
    "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/20-env.cron" \
    "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/30-filtered.cron" \
    "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/40-editor.cron"

  # Run a job the way cron does with that block: the rendered SHELL with -c,
  # in a clean environment carrying only the crontab variables. The job must
  # see where the token file is, never the token, and nothing may print, since
  # any output becomes cron mail.
  # Most accounts start without a token file (root on a fresh host, say);
  # the job must still run cleanly, with the path simply unset.
  rm -rf "$TEST_HOME/.config/gh"
  # shellcheck disable=SC2016 # The job shell expands these, not this one.
  _assert_eq "env loader: no token file leaves its path unset with no output" \
    "rc=0 file=[] token=" \
    "$("${DOT_TEST_ENV_CLEAN[@]}" HOME="$TEST_HOME" PATH="$cron_job_path:$DOT_TEST_SYSTEM_PATH" \
      SHELL="$cron_shell" BASH_ENV="$cron_bash_env" \
      "$cron_shell" -c 'set -eu; printf "rc=0 file=[%s] token=%s\n" "${SHDEPS_GITHUB_TOKEN_FILE-}" "${GH_TOKEN+set}"' 2>&1)"
  mkdir -p "$TEST_HOME/.config/gh"
  printf '%s\n' 'ghp_fixture' >"$TEST_HOME/.config/gh/github-pat"
  # shellcheck disable=SC2016 # The job shell expands these, not this one.
  _assert_eq "env loader: a cron job gets the token's path, not the token" \
    "file=[$TEST_HOME/.config/gh/github-pat] token=" \
    "$("${DOT_TEST_ENV_CLEAN[@]}" HOME="$TEST_HOME" PATH="$cron_job_path:$DOT_TEST_SYSTEM_PATH" \
      SHELL="$cron_shell" BASH_ENV="$cron_bash_env" \
      "$cron_shell" -c 'printf "file=[%s] token=%s\n" "${SHDEPS_GITHUB_TOKEN_FILE-}" "${GH_TOKEN+set}"' 2>&1)"
  # shellcheck disable=SC2016 # The job shell expands GH_TOKEN, not this one.
  _assert_eq "env loader: a GH_TOKEN the job sets itself wins" \
    "token=[ghp_job]" \
    "$("${DOT_TEST_ENV_CLEAN[@]}" HOME="$TEST_HOME" PATH="$cron_job_path:$DOT_TEST_SYSTEM_PATH" \
      SHELL="$cron_shell" BASH_ENV="$cron_bash_env" GH_TOKEN=ghp_job \
      "$cron_shell" -c 'printf "token=[%s]\n" "${GH_TOKEN-}"' 2>&1)"
  # A top block makes its environment apply to unmanaged jobs too. A later
  # explicit assignment must remain below the managed default and before its
  # own job, so the account owner can still override that default.
  printf '%s\n' '0 1 * * * unmanaged-before-override' \
    'SHELL=/bin/sh' 'BASH_ENV=/operator/env' 'PATH=/operator/bin' \
    '0 2 * * * unmanaged-after-override' | crontab -
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_eq "unmanaged jobs inherit managed shell, loader and PATH" \
    'SHELL BASH_ENV PATH' \
    "$(printf '%s\n' "$result" | awk '
      /unmanaged-before-override/ { exit }
      /^SHELL=/ { shell=1 }
      /^BASH_ENV=/ { env=1 }
      /^PATH=/ { path=1 }
      END { if (shell && env && path) print "SHELL BASH_ENV PATH" }
    ')"
  _assert_eq "later unmanaged PATH overrides the managed default" \
    '/operator/bin' \
    "$(printf '%s\n' "$result" | awk '
      /^PATH=/ { value=substr($0,6) }
      /unmanaged-after-override/ { print value; exit }
    ')"
  _assert_eq "later unmanaged shell and loader override managed defaults" \
    '/bin/sh /operator/env' \
    "$(printf '%s\n' "$result" | awk '
      /^SHELL=/ { shell=substr($0,7) }
      /^BASH_ENV=/ { env=substr($0,10) }
      /unmanaged-after-override/ { print shell, env; exit }
    ')"
  rm -rf "$TEST_HOME/.config/shell" "$TEST_HOME/.config/gh"
  unset cron_shell cron_bash_env cron_job_path

  # Idempotent — running again doesn't duplicate
  _run_cron_merge 2>/dev/null
  count=$(crontab -l 2>/dev/null | grep -c "dot update --cron" || true)
  _assert_eq "idempotent: one entry" "1" "$count"

  # Cron file with multiple entries → all installed
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
0 3 * * * $HOME/.local/bin/cleanup
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "multi: dot entry" "dot update --cron" "$result"
  _assert_contains "multi: cleanup entry" "cleanup" "$result"

  # Preserves non-managed cron entries
  echo "0 6 * * * /usr/bin/other-job" | crontab -
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "preserves other jobs" "other-job" "$result"
  _assert_contains "installs managed entry" "dot update --cron" "$result"
  case "$result" in
    '# dot-managed-cron begin'*) _pass "managed block precedes unmanaged jobs" ;;
    *) _fail "managed block precedes unmanaged jobs" ;;
  esac

  # A byte-identical block in the old appended position still needs migration.
  _legacy_block=$(printf '%s\n' "$result" | awk '
    /^# dot-managed-cron begin$/ { in_block=1 }
    in_block { print }
    /^# dot-managed-cron end$/ { exit }
  ')
  printf '%s\n\n%s\n' 'MAILTO=custom@example.invalid' "$_legacy_block" | crontab -
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  case "$result" in
    '# dot-managed-cron begin'*) _pass "unchanged legacy block moves to top" ;;
    *) _fail "unchanged legacy block moves to top" ;;
  esac
  _assert_contains "later unmanaged environment remains present" 'MAILTO=custom@example.invalid' "$result"
  _before_repeat=$result
  _run_cron_merge 2>/dev/null
  _assert_eq "top placement is idempotent" "$_before_repeat" "$(crontab -l 2>/dev/null)"

  # A substring-based block stripper must never consume user entries when a
  # marker is incomplete, duplicated or merely embedded in a command.
  for _bad_crontab in \
    $'# dot-managed-cron begin\n0 6 * * * keep-unclosed' \
    $'# dot-managed-cron end\n0 6 * * * keep-orphan' \
    $'0 6 * * * echo "# dot-managed-cron begin"\n0 7 * * * keep-embedded' \
    $'# dot-managed-cron begin\none\n# dot-managed-cron end\n# dot-managed-cron begin\ntwo\n# dot-managed-cron end\n0 7 * * * keep-duplicate'; do
    printf '%s\n' "$_bad_crontab" | crontab -
    _bad_status=0
    _run_cron_merge >/dev/null 2>&1 || _bad_status=$?
    _assert_eq "malformed marker refuses merge" 1 "$_bad_status"
    _assert_eq "malformed marker preserves the entire crontab" "$_bad_crontab" "$(crontab -l 2>/dev/null)"
  done
  _bad_crontab="$_legacy_block"$'\n# dot-managed-cron begin\n0 8 * * * keep-malformed-tail'
  printf '%s\n' "$_bad_crontab" | crontab -
  _bad_status=0
  _run_cron_merge >/dev/null 2>&1 || _bad_status=$?
  _assert_eq "valid prefix with malformed tail refuses idempotence" 1 "$_bad_status"
  _assert_eq "malformed tail remains byte-for-byte" "$_bad_crontab" "$(crontab -l 2>/dev/null)"
  # The strip-only path is subject to the same protection.
  printf '%s\n' '# filter: hosts=nonexistent-host-xyz' '0 1 * * * ignored' \
    >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _bad_crontab=$'# dot-managed-cron begin\n0 6 * * * keep-on-empty'
  printf '%s\n' "$_bad_crontab" | crontab -
  _bad_status=0
  _run_cron_merge >/dev/null 2>&1 || _bad_status=$?
  _assert_eq "malformed marker refuses empty-source strip" 1 "$_bad_status"
  _assert_eq "empty-source strip preserves malformed crontab" "$_bad_crontab" "$(crontab -l 2>/dev/null)"

  # Simulate another editor changing the crontab between the first listing
  # and the final pre-install listing; the merge must not overwrite it.
  printf '%s\n' '*/30 * * * * dot update --cron' >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _race_bin=$(_mock_bin)
  _race_state=$(_tmpfile)
  _race_count=$(_tmpfile)
  printf '%s\n' '0 1 * * * original' >"$_race_state"
  : >"$_race_count"
  cat >"$_race_bin/crontab" <<'SH'
#!/usr/bin/env bash
case ${1:-} in
  -l)
    if [[ -s $CRON_RACE_COUNT ]]; then
      printf '%s\n' '0 2 * * * concurrent-edit' >"$CRON_RACE_STATE"
    else
      printf '%s\n' seen >"$CRON_RACE_COUNT"
    fi
    cat "$CRON_RACE_STATE" ;;
  -) cat >"$CRON_RACE_STATE" ;;
  -r) : >"$CRON_RACE_STATE" ;;
esac
SH
  chmod +x "$_race_bin/crontab"
  _race_status=0
  DOT_TEST_CRONTAB="$_race_bin/crontab" CRON_RACE_COUNT="$_race_count" \
    CRON_RACE_STATE="$_race_state" _run_cron_merge >/dev/null 2>&1 || _race_status=$?
  _assert_eq "concurrent crontab edit refuses install" 1 "$_race_status"
  _assert_eq "concurrent crontab edit survives" '0 2 * * * concurrent-edit' "$(cat "$_race_state")"
  printf '%s\n' '# filter: hosts=nonexistent-host-xyz' '0 1 * * * ignored' \
    >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  printf '%s\n' "$_legacy_block" >"$_race_state"
  : >"$_race_count"
  _race_status=0
  DOT_TEST_CRONTAB="$_race_bin/crontab" CRON_RACE_COUNT="$_race_count" \
    CRON_RACE_STATE="$_race_state" _run_cron_merge >/dev/null 2>&1 || _race_status=$?
  _assert_eq "concurrent edit refuses strip-only removal" 1 "$_race_status"
  _assert_eq "concurrent edit survives strip-only removal" '0 2 * * * concurrent-edit' "$(cat "$_race_state")"

  # cron.local entries are merged with cron entries
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local" <<'EOF'
0 4 * * * $HOME/.local/bin/backup
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "local: tracked entry present" "dot update --cron" "$result"
  _assert_contains "local: local entry present" "backup" "$result"
  count=$(crontab -l 2>/dev/null | grep -c "dot-managed-cron begin" || true)
  _assert_eq "local: single managed block" "1" "$count"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # cron/cron.d fragments are merged after the base cron file and before cron.local.
  : >"$MOCK_CRONTAB"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
0 1 * * * $HOME/.local/bin/base-cron
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/20-later.cron" <<'EOF'
0 3 * * * $HOME/.local/bin/later-fragment
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-earlier.cron" <<'EOF'
0 2 * * * $HOME/.local/bin/earlier-fragment
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local" <<'EOF'
0 4 * * * $HOME/.local/bin/local-cron
EOF
  old_lc_all="${LC_ALL-}"
  old_lc_all_set=0
  [[ ${LC_ALL+x} ]] && old_lc_all_set=1
  LC_ALL=POSIX
  _run_cron_merge 2>/dev/null
  _assert_eq "cron/cron.d: LC_ALL restored after sorting" "POSIX" "${LC_ALL-}"
  if [[ $old_lc_all_set -eq 1 ]]; then
    LC_ALL="$old_lc_all"
  else
    unset LC_ALL
  fi
  result=$(crontab -l 2>/dev/null)
  _assert_contains "cron/cron.d: base entry present" "base-cron" "$result"
  _assert_contains "cron/cron.d: earlier fragment present" "earlier-fragment" "$result"
  _assert_contains "cron/cron.d: later fragment present" "later-fragment" "$result"
  _assert_contains "cron/cron.d: local entry present" "local-cron" "$result"
  python3 - "$result" <<'PY'
import sys

text = sys.argv[1]
order = [
    text.index("base-cron"),
    text.index("earlier-fragment"),
    text.index("later-fragment"),
    text.index("local-cron"),
]
raise SystemExit(0 if order == sorted(order) else 1)
PY
  _assert_eq "cron/cron.d: source order is base, fragments, local" "0" "$?"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # cron/cron.d fragments work without the base cron file so personal overlays can
  # own all active entries on hosts where base only provides the hook.
  : >"$MOCK_CRONTAB"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-only.cron" <<'EOF'
0 2 * * * $HOME/.local/bin/fragment-only
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "cron/cron.d-only: entry installed" "fragment-only" "$result"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"

  # Hidden metadata files are ignored. On macOS especially, accidental .DS_Store
  # files should not be treated as cron source and installed into the crontab.
  : >"$MOCK_CRONTAB"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/.DS_Store" <<'EOF'
this is not cron syntax
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/README" <<'EOF'
this visible documentation file is not cron syntax
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-visible.cron" <<'EOF'
0 2 * * * $HOME/.local/bin/visible-fragment
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "cron/cron.d hidden: visible entry installed" "visible-fragment" "$result"
  _assert_not_contains "cron/cron.d hidden: dotfile ignored" "this is not cron syntax" "$result"
  _assert_not_contains "cron/cron.d hidden: visible non-cron file ignored" \
    "visible documentation file" "$result"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"

  # A .replace group selects one cron policy before parsing. This lets overlays
  # carry mutually-exclusive schedules without the cron hook knowing which
  # environment names, hosts, or repos are involved.
  : >"$MOCK_CRONTAB"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/50-schedule.replace"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/50-schedule.replace/10-loser.cron" <<'EOF'
0 1 * * * $HOME/.local/bin/replaced-cron
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/50-schedule.replace/80-winner.cron" <<'EOF'
0 2 * * * $HOME/.local/bin/selected-cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "cron/cron.d replace: losing fragment skipped" "replaced-cron" "$result"
  _assert_contains "cron/cron.d replace: winning fragment installed" "selected-cron" "$result"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"

  # cron.local alone (no tracked cron file) works
  : >"$MOCK_CRONTAB"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local" <<'EOF'
0 5 * * * $HOME/.local/bin/local-only
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "local-only: entry installed" "local-only" "$result"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # Restore cron file for remaining tests
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF

  # Empty cron file strips old managed block
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "pre-remove: entry exists" "dot update --cron" "$result"
  : >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "remove: old entries stripped" "dot update --cron" "$result"
  _assert_not_contains "remove: markers stripped" "dot-managed-cron" "$result"

  # The owner's jobs stay when the block goes, and a crontab that refuses the new
  # list is no success.
  printf '%s\n\n%s\n' "$_legacy_block" '0 6 * * * owner-job' | crontab -
  _run_cron_merge 2>/dev/null
  _assert_contains "strip-only keeps the owner's jobs" owner-job "$(crontab -l 2>/dev/null)"
  _assert_not_contains "strip-only removes the block" dot-managed-cron "$(crontab -l 2>/dev/null)"
  _ro_bin=$(_mock_bin)
  cat >"$_ro_bin/crontab" <<'SH'
#!/usr/bin/env bash
[[ $1 == -l ]] && exec cat "$RO_TAB"
cat >/dev/null
exit 1
SH
  chmod +x "$_ro_bin/crontab"
  _ro_tab=$(_tmpfile)
  printf '%s\n' "$_legacy_block" >"$_ro_tab"
  _ro_rc=0
  RO_TAB=$_ro_tab DOT_TEST_CRONTAB=$_ro_bin/crontab _run_cron_merge </dev/null >/dev/null 2>&1 || _ro_rc=$?
  _assert_exit "a refused removal fails the merge" 1 "$_ro_rc"
  printf '%s\n' '1 1 * * * x' >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _ro_rc=0
  RO_TAB=$_ro_tab DOT_TEST_CRONTAB=$_ro_bin/crontab _run_cron_merge >/dev/null 2>&1 || _ro_rc=$?
  _assert_exit "a refused install fails the merge" 1 "$_ro_rc"

  # Comments-only cron file installs the comments
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
# descriptive comment
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "comments-only: comment installed" "descriptive comment" "$result"
  _assert_contains "comments-only: markers present" "dot-managed-cron begin" "$result"

  # Empty cron file preserves non-managed entries
  echo "0 6 * * * /usr/bin/other-job" | crontab -
  : >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "empty file: preserves other jobs" "other-job" "$result"

  # ---------------------------------------------------------------------------
  # Tests: cron filter directives
  # ---------------------------------------------------------------------------

  echo ""
  echo "=== Cron filter directives ==="

  _current_host=$(hostname -s 2>/dev/null || hostname 2>/dev/null)
  _current_host="${_current_host,,}"
  _current_os=$(uname -s | tr '[:upper:]' '[:lower:]')
  if [[ "$_current_os" == "darwin" ]]; then _current_os="macos"; fi
  _current_user=$(id -un 2>/dev/null || printf '%s' "${USER:-}")

  # Entries before any filter default to all
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter default: entry included" "dot update --cron" "$result"

  # Filter skips non-matching host
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=nonexistent-host-xyz
*/30 * * * * \$HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter host miss: entry skipped" "dot update --cron" "$result"

  # Filter includes matching host
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=$_current_host
*/30 * * * * \$HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter host match: entry included" "dot update --cron" "$result"

  # Filter reset with `# filter: *`
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=nonexistent-host-xyz
0 3 * * * \$HOME/.local/bin/skipped
# filter: *
*/30 * * * * \$HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter reset: filtered entry skipped" "skipped" "$result"
  _assert_contains "filter reset: reset entry included" "dot update --cron" "$result"

  # Platform filtering skips non-matching platform
  : >"$MOCK_CRONTAB"
  if [[ "$_current_os" == "linux" ]]; then
    _wrong_plat="macos"
  else
    _wrong_plat="linux"
  fi
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: platforms=$_wrong_plat
0 3 * * * \$HOME/.local/bin/wrong-platform
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter platform miss: entry skipped" "wrong-platform" "$result"

  # User filtering skips non-matching account
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: users=nonexistent-user-xyz
0 3 * * * \$HOME/.local/bin/wrong-user
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter user miss: entry skipped" "wrong-user" "$result"

  # Filtered-out entries remove an existing managed block
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
0 3 * * * $HOME/.local/bin/remove-when-filtered
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter remove setup: entry installed" "remove-when-filtered" "$result"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
# filter: users=nonexistent-user-xyz
0 3 * * * $HOME/.local/bin/remove-when-filtered
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter remove: old entry stripped" "remove-when-filtered" "$result"
  _assert_not_contains "filter remove: markers stripped" "dot-managed-cron" "$result"

  # User filtering includes matching account
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: users=$_current_user
0 3 * * * \$HOME/.local/bin/right-user
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter user match: entry included" "right-user" "$result"

  # User filtering supports comma-separated include lists
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: users=nonexistent-user-xyz,$_current_user
0 3 * * * \$HOME/.local/bin/user-list-match
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter user list: current user included" "user-list-match" "$result"

  # AND logic: matching host + wrong platform excludes
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=$_current_host platforms=$_wrong_plat
0 3 * * * \$HOME/.local/bin/and-logic
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter AND: right host + wrong platform skipped" "and-logic" "$result"

  # AND logic includes user filters
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=$_current_host users=nonexistent-user-xyz
0 3 * * * \$HOME/.local/bin/host-user-skip
# filter: hosts=$_current_host users=$_current_user
0 4 * * * \$HOME/.local/bin/host-user-keep
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter AND user: right host + wrong user skipped" "host-user-skip" "$result"
  _assert_contains "filter AND user: right host + right user included" "host-user-keep" "$result"

  # Multiple filter directives: each replaces previous
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=nonexistent-host-xyz
0 1 * * * \$HOME/.local/bin/skipped-entry
# filter: hosts=$_current_host
0 2 * * * \$HOME/.local/bin/included-entry
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter replace: first section skipped" "skipped-entry" "$result"
  _assert_contains "filter replace: second section included" "included-entry" "$result"

  # Missing key defaults to * (hosts only → all platforms)
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=$_current_host
*/30 * * * * \$HOME/.local/bin/dot update --cron
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_contains "filter missing key: hosts only, all platforms" "dot update --cron" "$result"

  # cron.local filter state independent from cron
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=nonexistent-host-xyz
0 1 * * * \$HOME/.local/bin/cron-filtered
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local" <<'EOF'
0 2 * * * $HOME/.local/bin/local-unfiltered
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter independence: cron entry filtered" "cron-filtered" "$result"
  _assert_contains "filter independence: local entry unfiltered" "local-unfiltered" "$result"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # cron/cron.d filter state is independent per fragment. A restrictive filter in
  # one personal overlay fragment must not leak into the next fragment.
  : >"$MOCK_CRONTAB"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-filtered.cron" <<'EOF'
# filter: users=nonexistent-user-xyz
0 1 * * * $HOME/.local/bin/fragment-filtered
EOF
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/20-unfiltered.cron" <<'EOF'
0 2 * * * $HOME/.local/bin/fragment-unfiltered
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter independence: cron/cron.d filtered entry skipped" "fragment-filtered" "$result"
  _assert_contains "filter independence: next cron/cron.d fragment resets" "fragment-unfiltered" "$result"
  rm -rf "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"
  mkdir -p "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d"

  # cron.local honors its own filter directives
  : >"$MOCK_CRONTAB"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron.local" <<EOF
# filter: users=nonexistent-user-xyz
0 1 * * * \$HOME/.local/bin/local-filtered
# filter: users=$_current_user
0 2 * * * \$HOME/.local/bin/local-included
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter local: non-matching entry skipped" "local-filtered" "$result"
  _assert_contains "filter local: matching entry included" "local-included" "$result"
  rm -f "$TEST_HOME/.config/dot/merge-hooks.d/cron.local"

  # Exclude syntax in filter
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=!$_current_host
0 3 * * * \$HOME/.local/bin/skip-this-host
# filter: hosts=!nonexistent-host-xyz
0 4 * * * \$HOME/.local/bin/keep-this-host
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter exclude: current host excluded" "skip-this-host" "$result"
  _assert_contains "filter exclude: other host not excluded" "keep-this-host" "$result"

  # Exclude syntax works for user filters
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: users=!$_current_user
0 3 * * * \$HOME/.local/bin/skip-this-user
# filter: users=!nonexistent-user-xyz
0 4 * * * \$HOME/.local/bin/keep-this-user
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter exclude: current user excluded" "skip-this-user" "$result"
  _assert_contains "filter exclude: other user not excluded" "keep-this-user" "$result"

  # Mixed user include/exclude filters apply exclusions first
  : >"$MOCK_CRONTAB"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: users=$_current_user,!$_current_user
0 3 * * * \$HOME/.local/bin/mixed-skip-this-user
# filter: users=$_current_user,!nonexistent-user-xyz
0 4 * * * \$HOME/.local/bin/mixed-keep-this-user
EOF
  _run_cron_merge 2>/dev/null
  result=$(crontab -l 2>/dev/null)
  _assert_not_contains "filter user mixed: current user excluded first" "mixed-skip-this-user" "$result"
  _assert_contains "filter user mixed: current user included" "mixed-keep-this-user" "$result"

  # The hook rewrites the whole crontab from its listing, so a listing
  # that failed must never pass for an empty crontab: that would replace
  # the user's own entries with the managed block alone.
  cron_flaky_bin=$(_mock_bin)
  cron_flaky_log=$(_tmpfile)
  cat >"$cron_flaky_bin/crontab" <<'SH'
#!/usr/bin/env bash
case ${1:-} in
  -l)
    printf '%s\n' "crontab: error reading the crontab: Input/output error" >&2
    exit 1
    ;;
  *) printf '%s\n' "$*" >>"$CRON_FLAKY_LOG" ;;
esac
SH
  cat >"$cron_flaky_bin/crontab-none" <<'SH'
#!/usr/bin/env bash
case ${1:-} in
  -l)
    printf '%s\n' "no crontab for tester" >&2
    exit 1
    ;;
  -) cat >>"$CRON_FLAKY_LOG" ;;
  *) printf '%s\n' "$*" >>"$CRON_FLAKY_LOG" ;;
esac
SH
  chmod +x "$cron_flaky_bin/crontab" "$cron_flaky_bin/crontab-none"
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  : >"$cron_flaky_log"
  cron_flaky_output=$(
    DOT_TEST_CRONTAB=$cron_flaky_bin/crontab CRON_FLAKY_LOG=$cron_flaky_log
    export DOT_TEST_CRONTAB CRON_FLAKY_LOG
    _run_cron_merge 2>&1
  )
  cron_flaky_rc=$?
  _assert_exit "failed listing: the merge reports failure" 1 "$cron_flaky_rc"
  _assert_eq "failed listing: the crontab is never written or removed" \
    "" "$(<"$cron_flaky_log")"
  _assert_contains "failed listing: the warning names crontab's message" \
    "crontab -l failed (crontab: error reading the crontab: Input/output error); crontab left unchanged" \
    "$cron_flaky_output"
  # When crontab says that the host does not allow this user, no update can
  # help: the merge skips the entries and says why.
  cat >"$cron_flaky_bin/crontab-refused" <<'SH'
#!/usr/bin/env bash
case ${1:-} in
  -l)
    printf '%s\n' 'You (tester) are not allowed to use this program (crontab)' >&2
    exit 1
    ;;
  *) printf '%s\n' "$*" >>"$CRON_FLAKY_LOG" ;;
esac
SH
  chmod +x "$cron_flaky_bin/crontab-refused"
  : >"$cron_flaky_log"
  cron_flaky_output=$(
    DOT_TEST_CRONTAB=$cron_flaky_bin/crontab-refused CRON_FLAKY_LOG=$cron_flaky_log
    export DOT_TEST_CRONTAB CRON_FLAKY_LOG
    _run_cron_merge 2>"$cron_flaky_bin/refused.err"
  )
  cron_flaky_rc=$?
  _assert_exit "refused listing: the merge succeeds" 0 "$cron_flaky_rc"
  _assert_eq "refused listing: the merge does not warn" \
    "" "$(<"$cron_flaky_bin/refused.err")"
  _assert_eq "refused listing: no install is attempted" "" "$(<"$cron_flaky_log")"
  _assert_contains "refused listing: the skip names crontab's reason" \
    "skipped: this host does not let you use crontab (You (tester) are not allowed to use this program (crontab)); scheduled jobs cannot be installed or changed here" \
    "$cron_flaky_output"
  # Some systems put the program's name in front.
  sed -i.bak "s/'You (tester)/'crontab: you (tester)/" "$cron_flaky_bin/crontab-refused"
  _assert_exit "refused listing: the merge succeeds with a program prefix" 0 "$(
    DOT_TEST_CRONTAB=$cron_flaky_bin/crontab-refused CRON_FLAKY_LOG=$cron_flaky_log
    export DOT_TEST_CRONTAB CRON_FLAKY_LOG
    _run_cron_merge >/dev/null 2>&1
    echo $?
  )"
  # Only those words, first and with crontab's status, count as a refusal.
  # Each line: the status, a tab, what crontab prints.
  while IFS=$'\t' read -r cron_flaky_status cron_flaky_text; do
    # shellcheck disable=SC2016 # the text of the stand-in, not its result
    printf '#!/usr/bin/env bash\n[[ $1 == -l ]] || { echo "$*" >>"$CRON_FLAKY_LOG"; exit 0; }\nprintf %%b %q >&2\nexit %s\n' \
      "$cron_flaky_text\\n" "$cron_flaky_status" >"$cron_flaky_bin/crontab-other"
    chmod +x "$cron_flaky_bin/crontab-other"
    : >"$cron_flaky_log"
    cron_flaky_rc=0
    cron_flaky_output=$(
      DOT_TEST_CRONTAB=$cron_flaky_bin/crontab-other CRON_FLAKY_LOG=$cron_flaky_log
      export DOT_TEST_CRONTAB CRON_FLAKY_LOG
      _run_cron_merge 2>&1
    ) || cron_flaky_rc=$?
    _assert_exit "not a refusal, still a failure: $cron_flaky_status $cron_flaky_text" 1 "$cron_flaky_rc"
    _assert_contains "not a refusal, still warned: $cron_flaky_status $cron_flaky_text" \
      "warning: crontab -l failed" "$cron_flaky_output"
    _assert_eq "not a refusal, nothing written: $cron_flaky_status $cron_flaky_text" "" "$(<"$cron_flaky_log")"
  done <<'EOF'
1	You (tester) are not allowed to access to (crontab) because of pam configuration.
1	crontab: must be suid to work properly
1	crontab: Permission denied
1	crontab: read error\nYou (tester) are not allowed to use this program (crontab)
2	You (tester) are not allowed to use this program (crontab)
126	You (tester) are not allowed to use this program (crontab)
1	
EOF
  # With nothing to install there is nothing to do, as before.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<EOF
# filter: hosts=nonexistent-host-xyz
0 3 * * * true
EOF
  : >"$cron_flaky_log"
  cron_flaky_output=$(
    DOT_TEST_CRONTAB=$cron_flaky_bin/crontab CRON_FLAKY_LOG=$cron_flaky_log
    export DOT_TEST_CRONTAB CRON_FLAKY_LOG
    _run_cron_merge 2>&1
  )
  cron_flaky_rc=$?
  _assert_exit "failed listing, nothing to install: the merge succeeds" 0 "$cron_flaky_rc"
  _assert_eq "failed listing, nothing to install: the crontab is untouched" \
    "" "$(<"$cron_flaky_log")"
  # "No crontab yet" is an empty crontab: the block is installed.
  cat >"$TEST_HOME/.config/dot/merge-hooks.d/cron/cron.d/10-base.cron" <<'EOF'
*/30 * * * * $HOME/.local/bin/dot update --cron
EOF
  : >"$cron_flaky_log"
  cron_flaky_output=$(
    DOT_TEST_CRONTAB=$cron_flaky_bin/crontab-none CRON_FLAKY_LOG=$cron_flaky_log
    export DOT_TEST_CRONTAB CRON_FLAKY_LOG
    _run_cron_merge 2>&1
  )
  cron_flaky_rc=$?
  _assert_exit "no crontab yet: the merge succeeds" 0 "$cron_flaky_rc"
  _assert_contains "no crontab yet: the managed block is installed" \
    "# dot-managed-cron begin" "$(<"$cron_flaky_log")"

  _assert_eq "cron test: PATH crontab is never invoked" \
    "" "$(<"$cron_path_log")"
}
