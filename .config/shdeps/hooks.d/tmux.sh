#!/usr/bin/env bash
# Install the base-owned tmux version from the reviewed tmux-builds archives.

# The checkout includes a generated copy of the shared CI pin, so normal
# deployment keeps its reviewed release even when the Actions repo advances.
_tmux_load_pin() {
  local lock=${BASH_SOURCE[0]%/*}/tmux-build.lock
  TMUX_BUILD_VERSION='' TMUX_BUILD_RELEASE='' TMUX_BUILD_REPORTED_VERSION=''
  TMUX_BUILD_LINUX_X86_64='' TMUX_BUILD_LINUX_ARM64=''
  TMUX_BUILD_MACOS_X86_64='' TMUX_BUILD_MACOS_ARM64=''
  [[ -f $lock && -r $lock ]] || return 1
  # shellcheck source=/dev/null
  . "$lock" || return 1
  [[ $TMUX_BUILD_VERSION =~ ^[0-9]+(\.[0-9]+)+[a-z]?$ &&
    ${TMUX_BUILD_RELEASE#v"$TMUX_BUILD_VERSION"-} =~ ^[0-9]+$ ]] || return 1
  # Older locks omit the field because their binaries reported upstream's version.
  TMUX_BUILD_REPORTED_VERSION=${TMUX_BUILD_REPORTED_VERSION:-$TMUX_BUILD_VERSION}
}

_tmux_root() {
  # ~/.local/share/tmux is application state (older setups kept tmux-resurrect data there),
  # so keep the managed executable in its own owned child directory.
  printf '%s/tmux/tmux-builds\n' "$(shdeps_install_dir)"
}

_tmux_legacy_root() {
  printf '%s/tmux\n' "$(shdeps_install_dir)"
}

_tmux_public() {
  printf '%s/tmux\n' "$(shdeps_bin_dir)"
}

_tmux_asset() {
  local platform arch asset checksum
  _tmux_load_pin || {
    shdeps_warn '  warning: missing or invalid tmux-build.lock'
    return 1
  }
  platform=$(shdeps_platform) || return 1
  arch=$(uname -m) || return 1
  case $platform:$arch in
    linux:x86_64 | linux:amd64 | wsl:x86_64 | wsl:amd64)
      asset=linux-x86_64
      checksum=$TMUX_BUILD_LINUX_X86_64
      ;;
    linux:aarch64 | linux:arm64 | wsl:aarch64 | wsl:arm64)
      asset=linux-arm64
      checksum=$TMUX_BUILD_LINUX_ARM64
      ;;
    macos:x86_64 | macos:amd64)
      asset=macos-x86_64
      checksum=$TMUX_BUILD_MACOS_X86_64
      ;;
    macos:aarch64 | macos:arm64)
      asset=macos-arm64
      checksum=$TMUX_BUILD_MACOS_ARM64
      ;;
    *)
      shdeps_warn '  warning: no pinned tmux build for this platform'
      return 1
      ;;
  esac
  [[ $checksum =~ ^[0-9a-f]{64}$ ]] || {
    shdeps_warn '  warning: invalid tmux archive checksum in tmux-build.lock'
    return 1
  }
  REPLY_URL="https://github.com/cgraf78/tmux-builds/releases/download/$TMUX_BUILD_RELEASE/tmux-$TMUX_BUILD_VERSION-$asset.tar.gz"
  REPLY_SHA256=$checksum
}

# With SHDEPS_RELEASE_DIR, Shdeps takes releases from a local folder instead of
# GitHub, for a machine without internet access, and so does this hook. Set
# REPLY to the place of the pinned archive in that folder, or fail when Shdeps
# downloads. Needs _tmux_asset.
_tmux_folder_archive() {
  [[ -n ${SHDEPS_RELEASE_DIR:-} ]] || return 1
  local asset=${REPLY_URL#https://github.com/}
  REPLY=${SHDEPS_RELEASE_DIR%/}/${asset/\/releases\/download\///}
}

# Whether the installed tmux stays because the folder does not hold the pinned
# one: whoever filled it left tmux out, for example since its server runs.
_tmux_kept() {
  [[ -n ${SHDEPS_RELEASE_DIR:-} ]] && _tmux_asset && _tmux_folder_archive && [[ ! -e $REPLY ]] &&
    _tmux_root_owned && "$(_tmux_root)/tmux" -V >/dev/null 2>&1
}

_tmux_sha256() {
  local path=$1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{ print $1; exit }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{ print $1; exit }'
  else
    return 1
  fi
}

_tmux_managed_root() {
  local root=$1 marker version
  marker=$root/.shdeps-tmux-build
  [[ -d $root && ! -L $root && -f $marker && ! -L $marker ]] || return 1
  version=$(<"$marker")
  [[ $version =~ ^version=[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]
}

_tmux_root_owned() {
  local root
  root=$(_tmux_root)
  _tmux_managed_root "$root"
}

_tmux_version_matches() {
  local reported
  reported=$("$1" -V 2>/dev/null) || return 1
  [[ $reported == "tmux $TMUX_BUILD_REPORTED_VERSION" ]]
}

# Endpoint security can refuse to start a binary until its owner approves it by
# content hash. Whether the staged binary $1 was refused: killed, or not
# permitted to launch (other launch errors also exit 126). Any other result is
# for _tmux_version_matches to judge.
_tmux_refused() {
  local status=0 error
  # The braces also catch what Bash itself prints about the launch, which the
  # C locale keeps in English.
  error=$({ LC_ALL=C && "$1" -V; } 2>&1 >/dev/null) || status=$?
  [[ $status -eq 137 || ($status -eq 126 && $error == *'Operation not permitted'*) ]]
}

# The refused release, its executable's SHA-256, and when, one per line. Each
# attempt downloads the archive again and may open an approval dialog, so an
# unattended update waits as long as Shdeps does for its own releases.
_TMUX_REFUSED_RETRY_SECS=$((6 * 60 * 60))
_tmux_refusal_record() {
  printf '%s/.tmux-builds.refused\n' "$(_tmux_legacy_root)"
}

# Sets REPLY to the SHA-256 when this update should leave the pinned release
# alone. A user at a terminal may just have approved it, so that always tries.
_tmux_recent_refusal() {
  local release='' sha256='' at='' now age
  # Older Shdeps versions do not tell; try as before.
  [[ ${SHDEPS_HOOK_ATTENDED:-1} == 0 ]] || return 1
  { read -r release && read -r sha256 && read -r at; } 2>/dev/null <"$(_tmux_refusal_record)" || return 1
  [[ $release == "$TMUX_BUILD_RELEASE" && $sha256 =~ ^[0-9a-f]{64}$ && $at =~ ^[0-9]{1,12}$ ]] || return 1
  now=$(date +%s) || return 1
  age=$((now - 10#$at))
  # A record from the future means that the clock moved.
  ((age >= 0 && age < _TMUX_REFUSED_RETRY_SECS)) || return 1
  REPLY=$sha256
}

# Shdeps shows a hook's warning only when it is at most 256 bytes of ASCII
# letters, digits, spaces and -_.:,() and otherwise drops all of it.
_tmux_warn_refused() {
  local kept=''
  [[ ! -x $(_tmux_root)/tmux ]] || kept='keeping the installed tmux: '
  shdeps_warn "  warning: ${kept}this system refused to start tmux ${TMUX_BUILD_RELEASE#v}. Approve SHA-256 $1 in its security software, then update again from a terminal"
}

_tmux_root_current() {
  local root marker
  root=$(_tmux_root)
  marker=$root/.shdeps-tmux-build
  _tmux_root_owned || return 1
  _tmux_load_pin || return 1
  [[ $(<"$marker") == "version=${TMUX_BUILD_RELEASE#v}" ]] || return 1
  [[ -x $root/tmux && ! -d $root/tmux ]] || return 1
  _tmux_version_matches "$root/tmux"
}

_tmux_public_target() {
  local public=$1 target
  [[ -L $public ]] || return 1
  target=$(readlink "$public") || return 1
  case $target in
    /*) ;;
    *) target=${public%/*}/$target ;;
  esac
  REPLY=$target
}

_tmux_public_owned() {
  local public root target
  public=$(_tmux_public)
  root=$(_tmux_root)
  _tmux_root_owned || return 1
  _tmux_public_target "$public" || return 1
  target=$REPLY
  [[ $target == "$root/tmux" ]]
}

_tmux_public_mise_owned() {
  local public target mise_link
  public=$(_tmux_public)
  _tmux_public_target "$public" || return 1
  target=$REPLY

  # The retired Mise hook used this stable intermediate symlink so its target
  # could move between versions without replacing the public command.
  mise_link=${public%/*}/.dot-mise/tmux
  [[ $target == "$mise_link" && -L $mise_link ]]
}

_tmux_public_legacy_owned() {
  local public target legacy_root
  _tmux_public_mise_owned && return 0
  public=$(_tmux_public)
  _tmux_public_target "$public" || return 1
  target=$REPLY

  legacy_root=$(_tmux_legacy_root)
  if [[ $target == "$legacy_root/tmux" ]] &&
    _tmux_managed_root "$legacy_root"; then
    return 0
  fi
  return 1
}

_tmux_remove_legacy_root() {
  local legacy_root
  legacy_root=$(_tmux_legacy_root)
  _tmux_managed_root "$legacy_root" || return 0
  rm -f -- "$legacy_root/tmux" "$legacy_root/.shdeps-tmux-build" || return 1
  rmdir "$legacy_root" 2>/dev/null || true
}

_tmux_publish() {
  local root public bin_dir temporary target retire_mise=0
  root=$(_tmux_root)
  public=$(_tmux_public)
  bin_dir=${public%/*}
  target=$root/tmux
  mkdir -p "$bin_dir" || return 1

  if [[ -e $public || -L $public ]]; then
    _tmux_public_mise_owned && retire_mise=1
    if ! _tmux_public_owned && ! _tmux_public_legacy_owned; then
      if [[ -x $public && ! -d $public ]]; then
        shdeps_warn "  warning: preserving non-Shdeps tmux command: $public"
        return 0
      fi
      shdeps_warn "  warning: refusing to replace non-Shdeps path: $public"
      return 1
    fi
  else
    ln -s "$target" "$public" || return 1
    return 0
  fi

  temporary=$(mktemp "$bin_dir/.tmux-link.XXXXXX") || return 1
  rm -f -- "$temporary" || return 1
  ln -s "$target" "$temporary" || return 1
  if ! mv -f -- "$temporary" "$public"; then
    rm -f -- "$temporary"
    return 1
  fi
  if [[ $retire_mise -eq 1 ]]; then
    rm -f -- "$bin_dir/.dot-mise/tmux" ||
      shdeps_warn '  warning: could not remove the retired Mise tmux link'
    rmdir "$bin_dir/.dot-mise" 2>/dev/null || true
  fi
}

_tmux_android_shadow() {
  local public
  public=$(_tmux_public)
  _tmux_public_target "$public" || return 1
  # A deleted payload leaves a dangling link; its exact installer-owned target
  # still identifies the shadow without requiring the missing ownership marker.
  [[ $REPLY == "$(_tmux_root)/tmux" ]] || _tmux_public_legacy_owned
}

_tmux_android_version() {
  # PATH may still select the incompatible Linux archive during recovery.
  [[ -n ${PREFIX:-} ]] || return 1
  "$PREFIX/bin/tmux" -V 2>/dev/null
}

exists() {
  if shdeps_platform_match android; then
    _tmux_android_shadow && return 1
    _tmux_android_version >/dev/null
    return
  fi

  local root public
  root=$(_tmux_root)
  public=$(_tmux_public)
  _tmux_root_current || _tmux_kept || return 1
  if _tmux_public_owned; then
    return 0
  fi
  _tmux_public_legacy_owned && return 1
  [[ -x $public && ! -d $public ]]
}

version() {
  if shdeps_platform_match android; then
    _tmux_android_version
    return
  fi
  "$(_tmux_root)/tmux" -V 2>/dev/null
}

install() {
  if shdeps_platform_match android; then
    # Android is a filter identity; Termux uses the apt installer.
    shdeps_pkg_install tmux || return 1
    _tmux_android_version >/dev/null || return 1
    if _tmux_android_shadow; then
      rm -f -- "$(_tmux_public)" || return 1
    fi
    return 0
  fi

  local root install_base stage archive candidate backup='' checksum
  _tmux_asset || return 1
  if _tmux_recent_refusal; then
    _tmux_warn_refused "$REPLY"
    return 1
  fi
  root=$(_tmux_root)
  install_base=${root%/*}
  mkdir -p "$install_base" || return 1
  stage=$(mktemp -d "$install_base/.tmux-stage.XXXXXX") || return 1
  archive=$stage/tmux.tar.gz
  candidate=$stage/install
  mkdir "$candidate" || {
    rm -rf -- "$stage"
    return 1
  }

  if _tmux_folder_archive; then
    if ! cp -- "$REPLY" "$archive" 2>/dev/null; then
      rm -rf -- "$stage"
      shdeps_warn '  warning: the pinned tmux archive is not in the release folder'
      return 1
    fi
  elif ! shdeps_curl -fsSL --no-netrc "$REPLY_URL" -o "$archive"; then
    rm -rf -- "$stage"
    shdeps_warn '  warning: tmux archive download failed'
    return 1
  fi
  checksum=$(_tmux_sha256 "$archive") || {
    rm -rf -- "$stage"
    shdeps_warn '  warning: no SHA-256 implementation is available'
    return 1
  }
  if [[ $checksum != "$REPLY_SHA256" ]]; then
    rm -rf -- "$stage"
    shdeps_warn '  warning: tmux archive checksum mismatch'
    return 1
  fi
  if ! tar --no-same-owner -xzf "$archive" -C "$candidate" ||
    [[ ! -x $candidate/tmux || -L $candidate/tmux || -d $candidate/tmux ]]; then
    rm -rf -- "$stage"
    shdeps_warn '  warning: tmux archive layout is invalid'
    return 1
  fi
  # Security software may take the file away together with the process.
  checksum=$(_tmux_sha256 "$candidate/tmux") || checksum=''
  if _tmux_refused "$candidate/tmux"; then
    rm -rf -- "$stage"
    printf '%s\n' "$TMUX_BUILD_RELEASE" "$checksum" "$(date +%s)" 2>/dev/null \
      >"$(_tmux_refusal_record)" || true
    _tmux_warn_refused "$checksum"
    return 1
  fi
  rm -f -- "$(_tmux_refusal_record)"
  if ! _tmux_version_matches "$candidate/tmux"; then
    rm -rf -- "$stage"
    shdeps_warn "  warning: tmux archive binary does not report the pinned version ${TMUX_BUILD_REPORTED_VERSION%%+*}"
    return 1
  fi
  rm -f -- "$archive"
  # Preserve the marker format across upgrades from the previous hook.
  printf 'version=%s\n' "${TMUX_BUILD_RELEASE#v}" >"$candidate/.shdeps-tmux-build" || {
    rm -rf -- "$stage"
    return 1
  }

  if [[ -e $root || -L $root ]]; then
    _tmux_root_owned || {
      rm -rf -- "$stage"
      shdeps_warn "  warning: refusing to replace unowned tmux payload: $root"
      return 1
    }
    backup=$(mktemp -d "$install_base/.tmux-backup.XXXXXX") || {
      rm -rf -- "$stage"
      return 1
    }
    rmdir "$backup" || return 1
    mv -- "$root" "$backup" || {
      rm -rf -- "$stage"
      return 1
    }
  fi
  if ! mv -- "$candidate" "$root"; then
    [[ -z $backup ]] || mv -- "$backup" "$root" || true
    rm -rf -- "$stage"
    return 1
  fi
  if ! _tmux_publish; then
    rm -rf -- "$root"
    [[ -z $backup ]] || mv -- "$backup" "$root" || true
    rm -rf -- "$stage"
    return 1
  fi
  local legacy_cleanup=0
  _tmux_remove_legacy_root || legacy_cleanup=1
  [[ -z $backup ]] || rm -rf -- "$backup"
  rm -rf -- "$stage"
  if [[ $legacy_cleanup -ne 0 ]]; then
    shdeps_warn '  warning: could not remove the previous managed tmux payload'
    return 1
  fi
}

uninstall() {
  local public root
  public=$(_tmux_public)
  root=$(_tmux_root)
  if _tmux_public_owned || _tmux_public_legacy_owned; then
    rm -f -- "$public"
  fi
  rm -f -- "$(_tmux_refusal_record)"
  _tmux_root_owned && rm -rf -- "$root"
  _tmux_remove_legacy_root
}
