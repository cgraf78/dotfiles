# shellcheck shell=bash
# Shared policy for the opt-in Shdeps hook, Dot merge, and Dot doctor.

_HERDR_CONFIG_MARKER='# dot-managed:herdr'

_herdr_enrolled() {
  local shdeps_config=$HOME/.config/shdeps
  [[ $EUID != 0 && -f $shdeps_config/herdr.opt-in &&
    -L $shdeps_config/99-herdr.local.conf &&
    $shdeps_config/99-herdr.local.conf -ef $shdeps_config/herdr.opt-in ]]
}

# Read the sole version pin as data. Callers may override the installed lock
# path when a public hook receives its configured source from Shdeps.
_herdr_pin() {
  local lock=${1:-$HOME/.config/shdeps/hooks.d/herdr-build.lock}
  [[ -f $lock && -r $lock ]] && IFS= read -r REPLY <"$lock" &&
    [[ $REPLY =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

_herdr_version_matches() {
  local expected=$1 binary=$2 reported
  shift 2
  reported=$("$@" "$binary" --version 2>/dev/null) || return 1
  [[ $reported == "herdr ${expected#v}" ]]
}

# Resolve the effective executable so a different PATH entry doesn't silently
# use an incompatible runtime. REPLY explains failure without starting it.
_herdr_probe() {
  local expected
  HERDR_BINARY=$(type -P herdr) || {
    REPLY='the Herdr executable is missing from PATH'
    return 1
  }
  _herdr_pin || {
    REPLY='the Herdr build lock is missing or invalid'
    return 1
  }
  expected=$REPLY
  if ! _herdr_version_matches "$expected" "$HERDR_BINARY" "$@"; then
    REPLY="$HERDR_BINARY must run as herdr ${expected#v}"
    return 1
  fi
}

# Resolve the key profile and CLI from one installed Termnav release. An
# older binary does not expose this asset, so it cannot activate the config.
_herdr_termnav_profile() {
  # Keep the path to the public command, not its current release symlink
  # target. The same spelling continues to work after Shdeps refreshes it.
  HERDR_TERMNAV_BINARY=$(type -P termnav) || return 1
  [[ $HERDR_TERMNAV_BINARY == /* && $HERDR_TERMNAV_BINARY != *[[:cntrl:]]* ]] || return 1
  REPLY=$("$@" "$HERDR_TERMNAV_BINARY" asset-path examples/herdr.toml 2>/dev/null) || return 1
  [[ $REPLY == /* && -f $REPLY && -s $REPLY ]]
}

_herdr_config_owned() {
  local first
  [[ -f $1 && ! -L $1 ]] && IFS= read -r first <"$1" &&
    [[ $first == "$_HERDR_CONFIG_MARKER" ]]
}
