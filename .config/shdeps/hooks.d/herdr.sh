# shellcheck shell=bash
# Install the supported Herdr binary directly from the locked GitHub release.

# shellcheck source=/dev/null
. "$HOME/.local/lib/dotfiles/herdr.sh" || return

_HERDR_LOCK=${BASH_SOURCE[0]%/*}/herdr-build.lock

_herdr_prepare() {
  local label=$1
  _herdr_locations && _herdr_pin "$_HERDR_LOCK" || return 1
  HERDR_PIN=$REPLY
  HERDR_SHA=$(awk -v label="$label" '$1 == label && NF == 2 {print $2}' "$_HERDR_LOCK") || return
  [[ $HERDR_SHA =~ ^[0-9a-f]{64}$ ]] || return 1
  HERDR_URL="https://github.com/$HERDR_RELEASE_REPO/releases/download/$HERDR_RELEASE_TAG/herdr-$label"
}

# With SHDEPS_RELEASE_DIR, Shdeps takes releases from a local folder instead of
# GitHub, for a machine without internet access, and so does this hook. Set
# REPLY to the place of the pinned program in that folder, or fail when Shdeps
# downloads. Needs _herdr_prepare.
_herdr_folder_asset() {
  [[ -n ${SHDEPS_RELEASE_DIR:-} ]] || return 1
  REPLY=${SHDEPS_RELEASE_DIR%/}/$HERDR_RELEASE_REPO/$HERDR_RELEASE_TAG/${HERDR_URL##*/}
}

# Whether the installed Herdr stays because the folder does not hold the pinned
# one: whoever filled it left Herdr out, for example since its server runs.
_herdr_kept() {
  _herdr_folder_asset && [[ ! -e $REPLY ]] && _herdr_owned_root && _herdr_owned_link &&
    { ! _santa_allows "$HERDR_PUBLIC" || "$HERDR_PUBLIC" --version >/dev/null 2>&1; }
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
  # Keep ownership and the public symlink stable when the release source
  # changes. This install root is separate from Herdr's data and live sessions.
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
  # One that Santa does not allow is still the right one, so do not start it.
  [[ -f $HERDR_PUBLIC && -x $HERDR_PUBLIC ]] && _herdr_sha_matches "$HERDR_PUBLIC" &&
    { ! _santa_allows "$HERDR_PUBLIC" || _herdr_version_matches "$HERDR_PIN" "$HERDR_PUBLIC"; }
}

exists() {
  _herdr_target || return 0
  _herdr_prepare "$REPLY" && { _herdr_current || _herdr_kept; } || return
  _santa_open_window herdr || :
}

version() {
  _herdr_target && _herdr_prepare "$REPLY" || return 1
  if _herdr_current; then
    printf '%s\n' "$HERDR_RELEASE_TAG"
  elif _herdr_kept; then
    _santa_allows "$HERDR_PUBLIC" && "$HERDR_PUBLIC" --version
  else
    return 1
  fi
}

install() (
  _herdr_target || return 0
  if ! _herdr_prepare "$REPLY"; then
    shdeps_warn '  Herdr: no supported pinned asset; check herdr-build.lock'
    return 1
  fi
  if [[ -e $HERDR_PUBLIC || -L $HERDR_PUBLIC ]] && ! _herdr_owned_link; then
    # An existing exact binary satisfies the pin, but neither
    # update nor prune may take ownership of that user-installed path.
    _herdr_current && return 0
    shdeps_warn "  preserving unmanaged Herdr command: $HERDR_PUBLIC; retire it before installing the pinned build"
    return 1
  fi
  if [[ -e $HERDR_INSTALL_ROOT || -L $HERDR_INSTALL_ROOT ]] && ! _herdr_owned_root; then
    shdeps_warn "  preserving unmanaged Herdr payload directory: $HERDR_INSTALL_ROOT"
    return 1
  fi

  local parent=${HERDR_INSTALL_ROOT%/*} stage staged allowed=0 opened=0
  umask 077
  mkdir -p -- "$parent" || return
  stage=$(mktemp -d "$parent/.herdr-download.XXXXXX") || return
  trap 'rm -rf -- "$stage"' EXIT
  # Santa's window shows the name of the file.
  staged=$stage/herdr
  if _herdr_folder_asset; then
    if ! cp -- "$REPLY" "$staged" 2>/dev/null; then
      shdeps_warn '  Herdr: the pinned program is not in the release folder'
      return 1
    fi
  else
    curl --proto '=https' --proto-redir '=https' --fail --location --silent --show-error \
      --retry 2 --max-time 120 --output "$staged" "$HERDR_URL" || return
  fi
  if ! _herdr_sha_matches "$staged"; then
    shdeps_warn '  Herdr: pinned release checksum mismatch'
    return 1
  fi
  chmod 0755 "$staged" || return
  _santa_allows "$staged" || allowed=$?
  if ((allowed)); then
    # Shdeps shows a warning only without a plus sign, so name no version.
    if ((allowed == 2)); then
      # An approval counts for its content, so a copy that goes away will do.
      ! _santa_open_window herdr || opened=1
      _santa_advice "$opened"
      shdeps_warn "  Herdr: the pinned build waits: $REPLY. SHA-256 $HERDR_SHA"
    else
      shdeps_warn '  Herdr: Santa gave no answer about the pinned build. The next update asks again'
    fi
    return 1
  fi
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
