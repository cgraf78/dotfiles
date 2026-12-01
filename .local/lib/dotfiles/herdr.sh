# shellcheck shell=bash
# Shared policy for the Shdeps hook, Dot merge, and Dot doctor.

_HERDR_CONFIG_MARKER='# dot-managed:herdr'
_HERDR_MISSING=2

# Shdeps filters the manifest by OS and account. These checks share the exact
# upstream build support with the config and doctor hooks. WSL uses Linux
# assets; Termux also reports Linux but has no managed Herdr build.
_herdr_target() {
  [[ $EUID != 0 && -z ${ANDROID_ROOT:-}${TERMUX_VERSION:-} &&
    ${PREFIX:-} != */com.termux/* && ${OSTYPE:-} != linux-android* ]] || return 1
  local system arch
  system=$(uname -s) || return
  arch=$(uname -m) || return
  case $system in
    Linux) system=linux ;;
    Darwin) system=macos ;;
    *) return 1 ;;
  esac
  case $arch in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) return 1 ;;
  esac
  REPLY=$system-$arch
}

# A release tag may name a rebuild without changing the runtime's version.
# Keep both in the lock so the installer and config checks agree.
_herdr_pin() {
  local lock=${1:-$HOME/.config/shdeps/hooks.d/herdr-build.lock}
  local version repository tag extra LC_ALL=C
  # A stable version can carry a build label without becoming a prerelease.
  local reported='^v(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}(\+[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*)?$'
  [[ -f $lock && -r $lock ]] &&
    IFS=' ' read -r version repository tag extra <"$lock" &&
    [[ -z $extra && $version =~ $reported &&
      $repository =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9][a-zA-Z0-9._-]*$ &&
      $tag =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
  REPLY=$version
  # These outputs are used by the Shdeps install hook, not config consumers.
  # shellcheck disable=SC2034
  HERDR_RELEASE_REPO=$repository
  # shellcheck disable=SC2034
  HERDR_RELEASE_TAG=$tag
}

_herdr_version_matches() {
  local expected=$1 binary=$2 reported
  shift 2
  reported=$("$@" "$binary" --version 2>/dev/null) || return 1
  [[ $reported == "herdr ${expected#v}" ]]
}

# Resolve the effective executable so a different PATH entry doesn't silently
# use an incompatible runtime. Return a distinct status when tools are absent
# so optional dependency providers can leave config unchanged. REPLY explains
# the result without starting a server.
_herdr_probe() {
  local expected
  HERDR_BINARY=$(type -P herdr) || {
    REPLY='the Herdr executable is missing from PATH'
    return "$_HERDR_MISSING"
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
