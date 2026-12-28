# shellcheck shell=bash
# Shared installer for the two pinned Core releases. The legacy Herdr
# installer is independent. The platform check covers the same four targets.
# shellcheck source=/dev/null
. "$HOME/.local/lib/dotfiles/herdr.sh" || return

_HC_LAUNCHER=$HOME/.local/lib/dotfiles/hc-tui-launch

_hc_locations() {
  local payloads public_bin
  payloads=$(shdeps_install_dir) || return
  public_bin=$(shdeps_bin_dir) || return
  [[ $payloads == /* && $public_bin == /* ]] || return 1
  HC_NAME=$1
  case $HC_NAME in
    hc)
      HC_REPO=herdrdev/herdr-core
      HC_MEMBER=herdr-core
      HC_ENTRY=herdr-core
      ;;
    hc-tui)
      HC_REPO=followcat/hc-tui
      HC_MEMBER=./hc-tui
      HC_ENTRY=launch
      ;;
    *) return 1 ;;
  esac
  HC_ROOT=${payloads%/}/$HC_REPO
  HC_PUBLIC=${public_bin%/}/$HC_NAME
  HC_ALIAS=''
  # Core's native SSH federation probes herdr-core, including when the
  # non-interactive remote PATH does not contain the user's bin directory.
  [[ $HC_NAME != hc ]] || HC_ALIAS=${public_bin%/}/herdr-core
  HC_BINARY=$HC_ROOT/${HC_MEMBER##*/}
  # The pinned program while Santa does not allow it. The installed one goes on.
  HC_WAITING=$HC_ROOT/waiting
}

_hc_prepare() {
  local target=$2 triple version source extra
  _hc_locations "$1" || return
  HC_PIN=$(awk -v name="$HC_NAME" '$1 == name && NF == 2 {print $2}' "$_HC_LOCK") || return
  version=${HC_PIN%%+*}
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  HC_SOURCE_REPO=$HC_REPO
  read -r HC_ARCHIVE_SHA HC_BINARY_SHA <<<"$(awk -v name="$HC_NAME" -v target="$target" \
    '$1 == name && $2 == target && NF == 4 {print $3, $4}' "$_HC_LOCK")" || return
  [[ $HC_ARCHIVE_SHA =~ ^[0-9a-f]{64}$ && $HC_BINARY_SHA =~ ^[0-9a-f]{64}$ ]] || return 1
  case $HC_NAME in
    hc)
      [[ $HC_PIN == "$version" ]] || return 1
      HC_TAG=$HC_PIN
      HC_ASSET="herdr-core-$target.tar.gz"
      HC_URL="https://releases.herdr.dev/core/$HC_TAG/$HC_ASSET"
      ;;
    hc-tui)
      # Keep the managed install identity independent of the release source.
      # A patched client uses upstream archive names with its own version and tag.
      source=$(awk '$1 == "hc-tui" && $2 == "source" {if (NF != 4) exit 1; print $3, $4}' "$_HC_LOCK") || return
      if [[ $HC_PIN == "$version" ]]; then
        [[ -z $source ]] || return 1
        HC_TAG=v$version
      else
        [[ $HC_PIN =~ ^[0-9]+\.[0-9]+\.[0-9]+\+cgraf78\.nav\.[1-9][0-9]*$ && $source != *$'\n'* ]] || return 1
        read -r HC_SOURCE_REPO HC_TAG extra <<<"$source" || return
        [[ $HC_SOURCE_REPO =~ ^[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+$ &&
          $HC_TAG == "v$version-nav.${HC_PIN##*.}" && -z $extra ]] || return 1
      fi
      case $target in
        linux-*) triple="${target#linux-}-unknown-linux-musl" ;;
        macos-*) triple="${target#macos-}-apple-darwin" ;;
        *) return 1 ;;
      esac
      HC_ASSET="hc-tui-$version-$triple.tar.gz"
      HC_URL="https://github.com/$HC_SOURCE_REPO/releases/download/$HC_TAG/$HC_ASSET"
      ;;
  esac
}

_hc_sha_matches() {
  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum <"$1") || return
  else
    actual=$(shasum -a 256 <"$1") || return
  fi
  [[ ${actual%%[[:space:]]*} == "$2" ]]
}

_hc_owned_root() {
  local mark=$HC_ROOT/.dotfiles-hc-build
  [[ -d $HC_ROOT && ! -L $HC_ROOT && -f $mark && ! -L $mark ]] &&
    [[ $(<"$mark") == "$HC_NAME" ]]
}

_hc_owned_link() {
  local link=${1:-$HC_PUBLIC}
  [[ -L $link && $(readlink "$link") == "$HC_ROOT/$HC_ENTRY" ]]
}

_hc_alias_present() {
  [[ -z $HC_ALIAS || -e $HC_ALIAS || -L $HC_ALIAS ]]
}

_hc_ensure_alias() {
  [[ -n $HC_ALIAS ]] || return 0
  _hc_owned_link "$HC_ALIAS" && return 0
  if _hc_alias_present; then
    shdeps_warn "  preserving unmanaged herdr-core command: $HC_ALIAS"
    return 0
  fi
  # The executable basename equals the alias. Naming its parent directory
  # prevents ln from creating a nested link if the alias becomes a directory.
  ln -s -- "$HC_ROOT/$HC_ENTRY" "${HC_ALIAS%/*}/"
}

_hc_reports_version() {
  local actual
  actual=$("$1" --version 2>/dev/null) || return
  [[ $actual == "$HC_NAME $HC_PIN" ]]
}

_hc_current() {
  _hc_owned_root && _hc_owned_link && [[ -f $HC_BINARY && ! -L $HC_BINARY && -x $HC_BINARY ]] &&
    _hc_sha_matches "$HC_BINARY" "$HC_BINARY_SHA" || return
  # One that Santa does not allow is still the right one, so do not start it.
  # Another download would change nothing.
  ! _santa_allows "$HC_BINARY" || _hc_reports_version "$HC_BINARY" || return
  if [[ $HC_NAME == hc-tui ]]; then
    [[ -f $HC_ROOT/launch && ! -L $HC_ROOT/launch && -x $HC_ROOT/launch ]] &&
      cmp -s "$_HC_LAUNCHER" "$HC_ROOT/launch"
  fi
}

_hc_folder_asset() {
  [[ -n ${SHDEPS_RELEASE_DIR:-} ]] || return 1
  REPLY=${SHDEPS_RELEASE_DIR%/}/$HC_SOURCE_REPO/$HC_TAG/$HC_ASSET
}

# Whether the installed program stays because the release folder does not hold the
# pinned one, which is not here yet either.
_hc_kept() {
  _hc_folder_asset && [[ ! -e $REPLY ]] && ! _hc_downloaded && _hc_owned_root && _hc_owned_link &&
    [[ -f $HC_BINARY && ! -L $HC_BINARY && -x $HC_BINARY ]] &&
    { ! _santa_allows "$HC_BINARY" || "$HC_PUBLIC" --version >/dev/null 2>&1; }
}

# Whether the pinned program was downloaded and checked before.
_hc_downloaded() {
  _hc_owned_root && [[ -f $HC_WAITING && ! -L $HC_WAITING ]] && _hc_sha_matches "$HC_WAITING" "$HC_BINARY_SHA"
}

# Whether another version is installed that stays in use.
_hc_installed() {
  _hc_owned_root && _hc_owned_link && [[ -f $HC_BINARY && ! -L $HC_BINARY && -x $HC_BINARY ]]
}

# Whether there is nothing to do but wait until the user approves the pinned
# program. The merge hook hc-tui.sh says so at every update.
_hc_waits() {
  _hc_installed && _hc_downloaded && ! _santa_allows "$HC_WAITING"
}

exists() {
  _herdr_target || return 0
  _hc_prepare "$1" "$REPLY" && { _hc_current || _hc_kept || _hc_waits; } || return
  _santa_open_window "$1" || :
  _hc_alias_present
}

version() {
  _herdr_target && _hc_prepare "$1" "$REPLY" || return 1
  if _hc_current; then
    printf '%s\n' "$HC_TAG"
  elif _hc_kept || _hc_waits; then
    _santa_allows "$HC_BINARY" && "$HC_PUBLIC" --version
  else
    return 1
  fi
}

# Create the folder of this tool, if it is not there, with the mark that it is ours.
_hc_own_root() {
  _hc_owned_root && return
  mkdir -m 0700 -- "$HC_ROOT" || return
  if ! printf '%s\n' "$HC_NAME" >"$HC_ROOT/.dotfiles-hc-build"; then
    rm -f -- "$HC_ROOT/.dotfiles-hc-build"
    rmdir -- "$HC_ROOT" 2>/dev/null || :
    return 1
  fi
}

install() (
  _herdr_target || return 0
  if ! _hc_prepare "$1" "$REPLY"; then
    shdeps_warn '  Core: no supported pinned asset; check hc-stack-build.lock'
    return 1
  fi
  if [[ -e $HC_PUBLIC || -L $HC_PUBLIC ]] && ! _hc_owned_link; then
    # hc-tui also needs our wrapper, so even a matching unmanaged binary
    # must remain under its owner's control.
    shdeps_warn "  preserving unmanaged $HC_NAME command: $HC_PUBLIC"
    return 1
  fi
  if [[ -e $HC_ROOT || -L $HC_ROOT ]] && ! _hc_owned_root; then
    shdeps_warn "  preserving unmanaged $HC_NAME payload directory: $HC_ROOT"
    return 1
  fi
  # Existing installs need only the additional native command, including
  # an offline install or one whose replacement waits for Santa approval.
  if ! _hc_alias_present && { _hc_current || _hc_kept || _hc_waits; }; then
    _hc_ensure_alias || return
    _santa_open_window "$1" || :
    return
  fi

  local parent=${HC_ROOT%/*} stage executable archive allowed=0 opened=0
  umask 077
  mkdir -p -- "$parent" || return
  stage=$(mktemp -d "$parent/.hc-download.XXXXXX") || return
  trap 'rm -rf -- "$stage"' EXIT
  executable=$stage/program
  archive=$stage/release.tar.gz
  if _hc_downloaded; then
    cp -- "$HC_WAITING" "$executable" || return
  elif _hc_folder_asset; then
    if ! cp -- "$REPLY" "$archive" 2>/dev/null; then
      # A forced offline update should also preserve an existing build
      # when its archive was deliberately omitted.
      _hc_kept && return 0
      shdeps_warn "  $HC_NAME: the pinned program is not in the release folder"
      return 1
    fi
  else
    curl --proto '=https' --proto-redir '=https' --fail --location --silent --show-error \
      --retry 2 --max-time 120 --output "$archive" "$HC_URL" || return
  fi
  if [[ -e $archive ]]; then
    if ! _hc_sha_matches "$archive" "$HC_ARCHIVE_SHA"; then
      shdeps_warn "  $HC_NAME: pinned archive checksum mismatch"
      return 1
    fi
    # Stream only the pinned executable member. No archive path, link or
    # permission is materialized in the filesystem.
    tar -xOzf "$archive" "$HC_MEMBER" >"$executable" || return
  fi
  if ! _hc_sha_matches "$executable" "$HC_BINARY_SHA"; then
    shdeps_warn "  $HC_NAME: pinned executable checksum mismatch"
    return 1
  fi
  chmod 0755 "$executable" || return
  _santa_allows "$executable" || allowed=$?
  if ((allowed)); then
    # Shdeps shows a warning only without a plus sign, so name the tag.
    _hc_own_root && [[ ! -d $HC_WAITING ]] && mv -f -- "$executable" "$HC_WAITING" || return
    if ((allowed == 2)); then
      # Its lasting place, not the one that goes when this ends.
      _SANTA_REFUSED=$HC_WAITING
      ! _santa_open_window "$HC_NAME" || opened=1
      _santa_advice "$opened"
      shdeps_warn "  $HC_NAME $HC_TAG waits: $REPLY. SHA-256 $HC_BINARY_SHA"
    elif ! _hc_installed; then
      shdeps_warn "  $HC_NAME $HC_TAG waits, since Santa gave no answer. The next update asks again"
    fi
    # Without an installed one, the tool is missing until then.
    _hc_installed && _hc_ensure_alias
    return
  fi
  if ! _hc_reports_version "$executable"; then
    shdeps_warn "  $HC_NAME: downloaded executable does not run as $HC_NAME $HC_PIN"
    return 1
  fi
  if [[ $HC_NAME == hc-tui ]]; then
    cp -- "$_HC_LAUNCHER" "$stage/launch" &&
      chmod 0755 "$stage/launch" || return
  fi
  _hc_own_root || return
  [[ ! -d $HC_BINARY && ! -L $HC_BINARY ]] || return 1
  if [[ $HC_NAME == hc-tui ]]; then
    [[ ! -d $HC_ROOT/launch && ! -L $HC_ROOT/launch ]] || return 1
    mv -f -- "$stage/launch" "$HC_ROOT/launch" || return
  fi
  mv -f -- "$executable" "$HC_BINARY" || return
  rm -f -- "$HC_WAITING"
  if ! _hc_owned_link; then
    mkdir -p -- "${HC_PUBLIC%/*}" || return
    [[ ! -e $HC_PUBLIC && ! -L $HC_PUBLIC ]] || return 1
    ln -s -- "$HC_ROOT/$HC_ENTRY" "$HC_PUBLIC" || return
  fi
  _hc_ensure_alias
)

uninstall() {
  [[ $EUID != 0 ]] || return 0
  _hc_locations "$1" || return
  _hc_owned_root || return 0
  if _hc_owned_link; then
    rm -f -- "$HC_PUBLIC" || return
  fi
  if [[ -n $HC_ALIAS ]] && _hc_owned_link "$HC_ALIAS"; then
    rm -f -- "$HC_ALIAS" || return
  fi
  rm -f -- "$HC_BINARY" "$HC_WAITING" "$HC_ROOT/.dotfiles-hc-build" || return
  if [[ $HC_NAME == hc-tui ]]; then
    rm -f -- "$HC_ROOT/launch" || return
  fi
  rmdir -- "$HC_ROOT" 2>/dev/null || :
}
