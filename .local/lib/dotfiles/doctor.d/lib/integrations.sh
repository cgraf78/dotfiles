# shellcheck shell=bash
# dot doctor: always-active shell integration checks.
#
# The termnav verdict probes the provider asset directly: resolve
# `cgraf78/termnav share/termnav/shell.sh` through the shdeps adapter
# and source only it in a minimal shell. A full interactive boot costs
# two shells and ~750ms, yet the verdict depends solely on whether the
# asset loads -- no other interactive file sets or clears the marker --
# so the narrow probe reports identical verdicts. The bash and zsh probes
# run in parallel, each with a private cache and under a deadline, so an
# asset that hangs cannot hold the doctor run.
# Known exotic-setup edge: the old probe inherited env.d-built PATH
# (~/bin, mise shims, homebrew...); the narrow probe sees ambient PATH
# plus the adapter fallbacks, so a shdeps reachable only via an
# env-added dir would flip ok to warn. Standard installs resolve via
# the ~/.local/bin fallback.

# Seconds each probe may take before it is reported as timed out.
_DR_TERMNAV_DEADLINE=10
# The same for Atuin's setup.
_DR_ATUIN_DEADLINE=10

# Probe the termnav asset in shell $1 with the private directory $2 as its
# cache; stdout and the exit status land in $2/out and $2/status. Runs as a
# background job of the worker, so a failing probe must not trip errexit
# before its status is recorded.
_dr_termnav_probe() {
  local shell_name=$1 base=$2 rc=0
  # shellcheck disable=SC2016 # The child shells expand their own variables.
  if [[ $shell_name == bash ]]; then
    XDG_CACHE_HOME="$base" _dr_run_bounded "$_DR_TERMNAV_DEADLINE" \
      bash --noprofile --norc -c '
        . "$HOME/.local/lib/dotfiles/shdeps-assets.sh"
        dot_shdeps_dep_source cgraf78/termnav share/termnav/shell.sh
        printf "termnav=%s\n" "${TERMNAV_SHELL_LOADED:-0}"
      ' </dev/null >"$base/out" 2>/dev/null || rc=$?
  else
    XDG_CACHE_HOME="$base" _dr_run_bounded "$_DR_TERMNAV_DEADLINE" \
      zsh -f -c '
        . "$HOME/.local/lib/dotfiles/shdeps-assets.sh"
        dot_shdeps_dep_source cgraf78/termnav share/termnav/shell.sh
        print -r -- "termnav=${TERMNAV_SHELL_LOADED:-0}"
      ' </dev/null >"$base/out" 2>/dev/null || rc=$?
  fi
  printf '%s\n' "$rc" >"$base/status"
}

# Render one probe's verdict. Status 125 can mean failed supervision or
# the command's own exit status, so it cannot confirm a healthy integration.
# Otherwise a nonzero exit from a shell that printed the marker still loaded
# the asset.
_dr_termnav_report() {
  local shell_name=$1 base=$2 status=1 output=''
  IFS= read -r status 2>/dev/null <"$base/status" || status=1
  IFS= read -r -d '' output 2>/dev/null <"$base/out" || true
  case $status in
    124 | 137)
      _dr_hint_row warn "termnav $shell_name integration timed out" \
        "sourcing the termnav shell asset in $shell_name took over ${_DR_TERMNAV_DEADLINE}s, so interactive $shell_name startup stalls too" \
        "run 'dot update' to reinstall it"
      ;;
    125)
      _dr_hint_row warn "termnav $shell_name integration unchecked" \
        "the probe could not complete (exit 125)" \
        "run 'dot update' to refresh the supervisor, then test sourcing termnav directly in $shell_name"
      ;;
    *)
      if [[ $output == *"termnav=1"* ]]; then
        _dr_ok "termnav $shell_name integration"
      else
        _dr_hint_row warn "termnav $shell_name integration unavailable" \
          "sourcing the termnav shell asset in $shell_name did not load it" "run 'dot update'"
      fi
      ;;
  esac
}

# `exit` waits for Atuin again when Atuin's hook changes in a way that
# zsh-atuin-exit.zsh does not know. Nobody would notice, so ask the installed
# Atuin for its hook and look whether the file takes it.
_dr_check_atuin_exit() {
  local output='' rc=0 hint="run 'atuin init zsh' to see why"
  command -v zsh >/dev/null 2>&1 || return 0
  if ! command -v atuin >/dev/null 2>&1; then
    _dr_skip "atuin exit integration" "atuin not installed"
    return
  fi
  # Only the setup's functions matter here, so what else it would start, such as
  # an update of the search index, goes to an empty stand-in.
  # shellcheck disable=SC2016 # The child shell expands its own variables.
  output=$(_dr_run_bounded "$_DR_ATUIN_DEADLINE" zsh -f -c '
    init=$(atuin init zsh --disable-up-arrow) && [[ -n $init ]] || exit 3
    atuin() { :; }
    eval "$init"
    . "$HOME/.local/lib/dotfiles/zsh-atuin-exit.zsh" || exit 4
    print -r -- "atuin-exit=${+functions[_atuin_preexec_wait]}"
  ' </dev/null 2>/dev/null) || rc=$?
  case $rc:$output in
    0:*atuin-exit=1*) _dr_ok "atuin exit integration" ;;
    0:*atuin-exit=0*)
      _dr_hint_row warn "atuin exit integration inactive" \
        "this Atuin saves a command in a way that is not known here, so every 'exit' waits for it; nothing is lost" \
        "add the call from '_atuin_preexec' in 'atuin init zsh' to ~/.local/lib/dotfiles/zsh-atuin-exit.zsh"
      ;;
    124:* | 137:*)
      _dr_hint_row warn "atuin exit integration timed out" \
        "'atuin init zsh' took over ${_DR_ATUIN_DEADLINE}s, so interactive zsh startup stalls too" \
        "run 'dot update' to reinstall Atuin"
      ;;
    *)
      # 4 is a missing or broken file of ours, not a fault of Atuin.
      ((rc == 4)) && hint="run 'dot update' to restore ~/.local/lib/dotfiles/zsh-atuin-exit.zsh"
      _dr_hint_row warn "atuin exit integration unchecked" \
        "the probe could not complete (exit $rc)" "$hint"
      ;;
  esac
}

_dr_check_shell_integrations() {
  _dr_section "Shell integrations"

  local tmp shell_name base i
  local -a shells=(bash) bases=() pids=()
  command -v zsh >/dev/null 2>&1 && shells+=(zsh)
  # Resolve the deadline runner once, before the probes fork.
  _dr_timeout_resolve
  if ! tmp=$(mktemp -d "${TMPDIR:-/tmp}/dot-doctor-termnav.XXXXXX" 2>/dev/null); then
    for shell_name in "${shells[@]}"; do
      _dr_hint_row warn "termnav $shell_name integration unchecked" \
        "could not create a temporary directory" "$_DR_TMPDIR_HINT"
    done
  else
    for shell_name in "${shells[@]}"; do
      # mktemp rather than mkdir: the probes need nothing else on PATH.
      if base=$(mktemp -d "$tmp/$shell_name.XXXXXX" 2>/dev/null); then
        _dr_termnav_probe "$shell_name" "$base" &
        pids+=("$!")
      else
        base=
        pids+=('')
      fi
      bases+=("$base")
    done
    for i in "${!shells[@]}"; do
      if [[ -z ${bases[i]} ]]; then
        _dr_hint_row warn "termnav ${shells[i]} integration unchecked" \
          "could not create a temporary directory" "$_DR_TMPDIR_HINT"
        continue
      fi
      wait "${pids[i]}" || true
      _dr_termnav_report "${shells[i]}" "${bases[i]}"
    done
    rm -rf "$tmp"
  fi
  if ((${#shells[@]} == 1)); then
    _dr_skip "termnav zsh integration" "zsh not installed"
  fi
  _dr_check_atuin_exit
}
