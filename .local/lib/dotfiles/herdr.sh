# shellcheck shell=bash
# Shared policy for the Shdeps hook, Dot merge, and Dot doctor.

# shellcheck source=santa.sh
. "${BASH_SOURCE[0]%/*}/santa.sh" || return

_HERDR_CONFIG_MARKER='# dot-managed:herdr'
_HERDR_MISSING=2
_HERDR_REFUSED=3
_HERDR_UNKNOWN=4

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

# Start program $2 for its version, so ask _santa_allows about it first.
_herdr_version_matches() {
  local expected=$1 binary=$2 reported
  shift 2
  reported=$("$@" "$binary" --version 2>/dev/null) || return 1
  [[ $reported == "herdr ${expected#v}" ]]
}

# Resolve the effective executable so a different PATH entry doesn't silently
# use an incompatible runtime. Return a distinct status when tools are absent
# so optional dependency providers can leave config unchanged, and others when
# Santa refuses Herdr or gives no answer about it: then it was not started.
# REPLY explains the result without starting a server.
_herdr_probe() {
  local expected allowed=0
  HERDR_BINARY=$(type -P herdr) || {
    REPLY='the Herdr executable is missing from PATH'
    return "$_HERDR_MISSING"
  }
  _herdr_pin || {
    REPLY='the Herdr build lock is missing or invalid'
    return 1
  }
  expected=$REPLY
  _santa_allows "$HERDR_BINARY" || allowed=$?
  if ((allowed == 2)); then
    REPLY="$HERDR_BINARY waits until you approve it in Santa"
    return "$_HERDR_REFUSED"
  elif ((allowed)); then
    REPLY="Santa gave no answer about $HERDR_BINARY"
    return "$_HERDR_UNKNOWN"
  fi
  if ! _herdr_version_matches "$expected" "$HERDR_BINARY" "$@"; then
    REPLY="$HERDR_BINARY must run as herdr ${expected#v}"
    return 1
  fi
}

# Whether the Herdr whose version _herdr_probe did not accept is one that an update
# from a release folder (SHDEPS_RELEASE_DIR, see the Shdeps hook) left in place:
# this repository's own install, still able to start, with no pinned build in
# the folder. Needs the results of _herdr_probe. Sets REPLY to its version.
_herdr_left_in_place() {
  local target
  [[ -n ${SHDEPS_RELEASE_DIR:-} && -n ${HERDR_BINARY:-} && -L $HERDR_BINARY ]] || return 1
  target=$(readlink -- "$HERDR_BINARY") || return 1
  [[ $target == /* && -f ${target%/*}/.dotfiles-herdr-build ]] || return 1
  _herdr_target || return 1
  target=$REPLY
  _herdr_pin || return 1
  [[ ! -e ${SHDEPS_RELEASE_DIR%/}/$HERDR_RELEASE_REPO/$HERDR_RELEASE_TAG/herdr-$target ]] || return 1
  REPLY=$("$@" "$HERDR_BINARY" --version 2>/dev/null)
}

# Set REPLY to the program behind the command $1, `hc` or `hc-tui`, which can be our launcher.
_hc_program() {
  local target
  REPLY=$(type -P "$1") || return
  target=$(readlink "$REPLY") || return 0
  [[ -f ${target%/*}/.dotfiles-hc-build ]] || return 0
  case $1 in
    hc) REPLY=${target%/*}/herdr-core ;;
    *) REPLY=${target%/*}/$1 ;;
  esac
}

# Read the selected release and both digests for this platform. The installer
# and live activation must agree on the exact bytes that may run.
_hc_release_pin() {
  local name=$1 target=$2 lock=$3
  # Outputs used by the installer and Core activation hook.
  # shellcheck disable=SC2034
  HC_PIN=$(awk -v name="$name" '$1 == name && NF == 2 {print $2}' "$lock") || return
  read -r HC_ARCHIVE_SHA HC_BINARY_SHA <<<"$(awk -v name="$name" -v target="$target" \
    '$1 == name && $2 == target && NF == 4 {print $3, $4}' "$lock")" || return
  [[ $HC_ARCHIVE_SHA =~ ^[0-9a-f]{64}$ && $HC_BINARY_SHA =~ ^[0-9a-f]{64}$ ]]
}

_hc_sha() {
  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum <"$1") || return
  else
    actual=$(shasum -a 256 <"$1") || return
  fi
  printf '%s\n' "${actual%%[[:space:]]*}"
}

_hc_sha_matches() {
  local actual
  actual=$(_hc_sha "$1") || return
  [[ $actual == "$2" ]]
}

# Followcat currently publishes only Linux x86-64. Native Core on other
# supported platforms follows the official release feed.
_hc_core_channel() {
  if [[ $1 == linux-x86_64 ]]; then
    REPLY=${DOTFILES_HC_CHANNEL:-followcat}
  else
    REPLY=${DOTFILES_HC_CHANNEL:-official}
  fi
  [[ $REPLY == official || ($REPLY == followcat && $1 == linux-x86_64) ]]
}

_hc_core_version_valid() {
  [[ $1 =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-followcat\.[1-9][0-9]{0,8})?$ ]]
}

# Read the receipt attached to the exact installed bytes. Publish a receipt
# before replacing the executable, so an interrupted update can identify
# either the old or the new binary without guessing its provenance.
_hc_core_verified() {
  local binary=$1 receipt sha name version archive extra root marker
  [[ -f $binary && ! -L $binary && -O $binary && -x $binary ]] || return 1
  root=${binary%/*}
  marker=$root/.dotfiles-hc-build
  [[ -d $root && ! -L $root && -O $root && -f $marker && ! -L $marker &&
    -O $marker && $(<"$marker") == hc ]] || return 1
  sha=$(_hc_sha "$binary") || return
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 1
  receipt=$root/.verified-$sha
  [[ -f $receipt && ! -L $receipt && -O $receipt ]] || return 1
  read -r name version archive extra <"$receipt" || return
  [[ $name == hc && -z $extra ]] && _hc_core_version_valid "$version" || return 1
  if [[ $version == *-followcat.* ]]; then
    [[ $archive == - ]] || return 1
  else
    [[ $archive =~ ^[0-9a-f]{64}$ ]] || return 1
  fi
  REPLY=$version
  # The native fork helper owns archive verification. For official releases
  # the receipt also remembers the exact manifest digest.
  # shellcheck disable=SC2034
  HC_VERIFIED_ARCHIVE=$archive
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
