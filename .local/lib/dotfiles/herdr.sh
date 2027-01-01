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

# The folder, beside the installed program, for the version that Santa does not allow yet.
_HC_NEXT=next

# Set REPLY to the place of that version of the installed program $1. Santa's window shows
# the name of the file and little else, so it is the name of the program.
_hc_waiting() {
  REPLY=${1%/*}/$_HC_NEXT/${1##*/}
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

# The Followcat builds are Linux x86-64 only. The temporary local release
# bridges Ovis compatibility until Followcat publishes the metadata fix.
# Restore the default to followcat when that release is available.
_hc_core_channel() {
  if [[ $1 == linux-x86_64 ]]; then
    REPLY=${DOTFILES_HC_CHANNEL:-followcat-local}
  else
    REPLY=${DOTFILES_HC_CHANNEL:-official}
  fi
  [[ $REPLY == official || (($REPLY == followcat || $REPLY == followcat-local) && $1 == linux-x86_64) ]]
}

_hc_core_version_valid() {
  [[ $1 =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-followcat\.[1-9][0-9]{0,8}|\+followcat\.[1-9][0-9]{0,8}(\.local)?)?$ ]]
}

# The distinct local build marker makes a source switch unambiguous even
# when Followcat publishes the same base version and fork revision.
_hc_core_version_channel() {
  _hc_core_version_valid "$1" || return 1
  case $1 in
    *+followcat.*.local) REPLY=followcat-local ;;
    *followcat.*) REPLY=followcat ;;
    *) REPLY=official ;;
  esac
}

# One release policy for installation and for activating running managed
# cores. At an equal upstream version, a channel change is deliberate and
# fork revisions are ordered numerically. Build metadata preserves stable
# SemVer precedence for Ovis: do not regress to a legacy prerelease at the
# same base, even if its revision number is higher.
_hc_core_not_older() {
  local candidate=$1 current=$2 i
  local -a candidate_parts current_parts
  _hc_core_version_valid "$candidate" && _hc_core_version_valid "$current" || return 1
  IFS=.-+ read -r -a candidate_parts <<<"$candidate"
  IFS=.-+ read -r -a current_parts <<<"$current"
  for i in 0 1 2; do
    ((10#${candidate_parts[i]} == 10#${current_parts[i]})) && continue
    ((10#${candidate_parts[i]} > 10#${current_parts[i]}))
    return
  done
  [[ $candidate == *followcat.* && $current == *followcat.* ]] || return 0
  [[ $current != *+followcat.* || $candidate == *+followcat.* ]] || return 1
  ((10#${candidate_parts[4]} >= 10#${current_parts[4]}))
}

_hc_core_fork_repo() {
  case $1 in
    followcat) REPLY=followcat/herdr-core ;;
    followcat-local) REPLY=cgraf78/herdr-core ;;
    *) return 1 ;;
  esac
}

_hc_tui_version_valid() {
  [[ $1 =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\+cgraf78\.[a-z0-9]+([.-][a-z0-9]+)*\.[1-9][0-9]{0,8}$ ]]
}

_hc_version_valid() {
  case $1 in
    hc) _hc_core_version_valid "$2" ;;
    hc-tui) _hc_tui_version_valid "$2" ;;
    *) return 1 ;;
  esac
}

# Read the receipt attached to the exact bytes $2 of tool $1, installed or waiting.
# Publish a receipt before replacing the executable, so an interrupted
# update can identify either the old or the new binary without guessing
# its provenance.
_hc_verified() {
  local name=$1 binary=$2 receipt sha receipt_name version archive extra folder root marker
  [[ -f $binary && ! -L $binary && -O $binary && -x $binary ]] || return 1
  folder=${binary%/*}
  root=$folder
  # The receipts of both are beside the installed one.
  [[ ${folder##*/} != "$_HC_NEXT" ]] || root=${folder%/*}
  marker=$root/.dotfiles-hc-build
  [[ -d $folder && ! -L $folder && -O $folder && -d $root && ! -L $root && -O $root && -f $marker && ! -L $marker &&
    -O $marker && $(<"$marker") == "$name" ]] || return 1
  sha=$(_hc_sha "$binary") || return
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 1
  receipt=$root/.verified-$sha
  [[ -f $receipt && ! -L $receipt && -O $receipt ]] || return 1
  read -r receipt_name version archive extra <"$receipt" || return
  [[ $receipt_name == "$name" && -z $extra ]] && _hc_version_valid "$name" "$version" || return 1
  if [[ $name == hc ]] && _hc_core_version_channel "$version" && [[ $REPLY == official ]]; then
    # Official Core's receipt remembers the exact manifest digest. Every
    # GitHub-release channel leaves archive verification to Shdeps.
    [[ $archive =~ ^[0-9a-f]{64}$ ]] || return 1
  else
    [[ $archive == - ]] || return 1
  fi
  REPLY=$version
  # shellcheck disable=SC2034
  HC_VERIFIED_ARCHIVE=$archive
  # The activation hook binds its restart request to these exact bytes.
  # shellcheck disable=SC2034
  HC_VERIFIED_SHA=$sha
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
