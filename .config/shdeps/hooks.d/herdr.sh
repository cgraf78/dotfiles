# shellcheck shell=bash
# Install the opted-in Herdr binary directly from the pinned upstream release.

# shellcheck source=/dev/null
. "$HOME/.local/lib/dotfiles/herdr.sh" || return

_HERDR_LOCK=${BASH_SOURCE[0]%/*}/herdr-build.lock

_herdr_asset() {
  local platform arch label
  _herdr_pin "$_HERDR_LOCK" || return 1
  HERDR_PIN=$REPLY
  platform=$(shdeps_platform) || return
  arch=$(uname -m) || return
  case $platform:$arch in
    linux:x86_64 | linux:amd64 | wsl:x86_64 | wsl:amd64) label=linux-x86_64 ;;
    linux:aarch64 | linux:arm64 | wsl:aarch64 | wsl:arm64) label=linux-aarch64 ;;
    macos:x86_64 | macos:amd64) label=macos-x86_64 ;;
    macos:aarch64 | macos:arm64) label=macos-aarch64 ;;
    *) return 1 ;;
  esac
  HERDR_SHA=$(awk -v label="$label" '$1 == label && NF == 2 {print $2}' "$_HERDR_LOCK") || return
  [[ $HERDR_SHA =~ ^[0-9a-f]{64}$ ]] || return 1
  HERDR_URL="https://github.com/herdrdev/herdr/releases/download/$HERDR_PIN/herdr-$label"
}

_herdr_sha_matches() {
  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum <"$1") || return
  else
    actual=$(shasum -a 256 <"$1") || return
  fi
  [[ ${actual%%[[:space:]]*} == "$HERDR_SHA" ]]
}

_herdr_locations() {
  local payloads public_bin
  payloads=$(shdeps_install_dir) || return
  public_bin=$(shdeps_bin_dir) || return
  [[ $payloads == /* && $public_bin == /* ]] || return 1
  # Separate the managed payload from Herdr's native data and session state.
  HERDR_INSTALL_ROOT=${payloads%/}/herdrdev/herdr
  HERDR_PUBLIC=${public_bin%/}/herdr
}

_herdr_owned_root() {
  local mark=$HERDR_INSTALL_ROOT/.dotfiles-herdr-build
  [[ -d $HERDR_INSTALL_ROOT && ! -L $HERDR_INSTALL_ROOT && -f $mark && ! -L $mark ]] &&
    [[ $(<"$mark") == 'dotfiles-herdr-build' ]]
}

_herdr_owned_link() {
  [[ -L $HERDR_PUBLIC && $(readlink "$HERDR_PUBLIC") == "$HERDR_INSTALL_ROOT/herdr" ]]
}

_herdr_current() {
  [[ -f $HERDR_PUBLIC && -x $HERDR_PUBLIC ]] && _herdr_sha_matches "$HERDR_PUBLIC" &&
    _herdr_version_matches "$HERDR_PIN" "$HERDR_PUBLIC"
}

exists() {
  _herdr_enrolled || return 0
  _herdr_locations && _herdr_asset && _herdr_current
}

version() {
  _herdr_enrolled && _herdr_locations && _herdr_asset && _herdr_current || return 1
  printf '%s\n' "$HERDR_PIN"
}

install() (
  _herdr_enrolled || return 0
  if ! _herdr_locations || ! _herdr_asset; then
    shdeps_warn '  Herdr: no supported pinned asset; check herdr-build.lock'
    return 1
  fi
  if [[ -e $HERDR_PUBLIC || -L $HERDR_PUBLIC ]] && ! _herdr_owned_link; then
    # An existing exact upstream binary satisfies the pin, but neither
    # update nor prune may take ownership of that user-installed path.
    _herdr_current && return 0
    shdeps_warn "  preserving unmanaged Herdr command: $HERDR_PUBLIC; retire it before installing the pinned build"
    return 1
  fi
  if [[ -e $HERDR_INSTALL_ROOT || -L $HERDR_INSTALL_ROOT ]] && ! _herdr_owned_root; then
    shdeps_warn "  preserving unmanaged Herdr payload directory: $HERDR_INSTALL_ROOT"
    return 1
  fi

  local parent=${HERDR_INSTALL_ROOT%/*} staged
  umask 077
  mkdir -p -- "$parent" || return
  staged=$(mktemp "$parent/.herdr-download.XXXXXX") || return
  trap 'rm -f -- "$staged"' EXIT
  curl --proto '=https' --proto-redir '=https' --fail --location --silent --show-error \
    --retry 2 --max-time 120 --output "$staged" "$HERDR_URL" || return
  if ! _herdr_sha_matches "$staged"; then
    shdeps_warn '  Herdr: pinned release checksum mismatch'
    return 1
  fi
  chmod 0755 "$staged" || return
  if ! _herdr_version_matches "$HERDR_PIN" "$staged"; then
    shdeps_warn "  Herdr: downloaded executable does not run as herdr ${HERDR_PIN#v}"
    return 1
  fi

  if ! _herdr_owned_root; then
    mkdir -m 0700 -- "$HERDR_INSTALL_ROOT" || return
    if ! printf 'dotfiles-herdr-build\n' >"$HERDR_INSTALL_ROOT/.dotfiles-herdr-build"; then
      rm -f -- "$HERDR_INSTALL_ROOT/.dotfiles-herdr-build"
      rmdir -- "$HERDR_INSTALL_ROOT" 2>/dev/null || :
      return 1
    fi
  fi
  local executable=$HERDR_INSTALL_ROOT/herdr
  # A rename over a directory can otherwise write *inside* that directory.
  [[ ! -d $executable ]] || return 1
  mv -f -- "$staged" "$executable" || return
  _herdr_owned_link && return 0
  mkdir -p -- "${HERDR_PUBLIC%/*}" || return
  # A user may have restored a command while the download ran. Never let ln
  # interpret that existing public path as a destination directory.
  [[ ! -e $HERDR_PUBLIC && ! -L $HERDR_PUBLIC ]] || return 1
  ln -s -- "$executable" "$HERDR_PUBLIC"
)

uninstall() {
  [[ $EUID != 0 ]] || return 0
  _herdr_locations || return
  _herdr_owned_root || return 0
  if _herdr_owned_link; then
    rm -f -- "$HERDR_PUBLIC" || return
  fi
  rm -f -- "$HERDR_INSTALL_ROOT/herdr" "$HERDR_INSTALL_ROOT/.dotfiles-herdr-build" || return
  rmdir -- "$HERDR_INSTALL_ROOT" 2>/dev/null || :
}
