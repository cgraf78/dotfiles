# shellcheck shell=bash
# Rolling Core installation. The GitHub fork uses Shdeps' native release
# installer; official Core has its own HTTPS manifest instead of GH releases.
# hc-stack-install.sh supplies the existing managed path and alias helpers.

_hc_core_latest() {
  local target=$1 channel release root redirect metadata
  _hc_core_channel "$target" || return 1
  channel=$REPLY
  HC_PIN='' HC_ARCHIVE_SHA=-
  if [[ $channel == followcat ]]; then
    root=https://github.com/followcat/herdr-core/releases
    if [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
      release=$(jq -er 'first(.[] | select(.draft == false and .prerelease == false)) | .tag_name' \
        "$SHDEPS_RELEASE_DIR/followcat/herdr-core/releases.json") || return 1
    else
      # As in the existing google-java-format hook, avoid a REST request on
      # every current-version check. The native installer resolves and checks
      # the actual artifact when the exact release tag changes.
      redirect=$(shdeps_curl -fsS --no-location --no-netrc -H 'Authorization:' \
        -o /dev/null -w '%{redirect_url}' "$root/latest") || return 1
      release=${redirect#"$root/tag/"}
      [[ $redirect == "$root/tag/$release" ]] || return 1
    fi
    [[ $release == v*-followcat.* ]] && _hc_core_version_valid "${release#v}" || return 1
    HC_PIN=${release#v}
    return 0
  fi

  if [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
    metadata=$(cat "$SHDEPS_RELEASE_DIR/herdrdev/herdr-core/latest.json") || return 1
  else
    metadata=$(shdeps_curl -fsSL --no-netrc -H 'Authorization:' \
      https://releases.herdr.dev/core/latest.json) || return 1
  fi
  HC_PIN=$(jq -er '.version | strings' <<<"$metadata") &&
    _hc_core_version_valid "$HC_PIN" && [[ $HC_PIN != *-followcat.* ]] || return 1
  HC_ASSET=herdr-core-$target.tar.gz
  HC_URL=https://releases.herdr.dev/core/$HC_PIN/$HC_ASSET
  HC_ARCHIVE_SHA=$(jq -er --arg target "$target" --arg url "$HC_URL" '
    select(.generation == 1) | .targets[$target] | select(.url == $url) | .sha256 | strings
  ' <<<"$metadata") || return 1
  [[ $HC_ARCHIVE_SHA =~ ^[0-9a-f]{64}$ ]]
}

# A single comparison policy also guards installation before replacing the
# executable, so an old release folder cannot leave a newer live Core with
# an older executable on disk. A selected channel change at the same base
# version is deliberate. Within a fork, compare the revision numerically.
_hc_core_not_older() {
  local candidate=$1 current=$2 i
  local -a wanted installed
  IFS=.- read -r -a wanted <<<"$candidate"
  IFS=.- read -r -a installed <<<"$current"
  for i in 0 1 2; do
    ((10#${wanted[i]} == 10#${installed[i]})) && continue
    ((10#${wanted[i]} > 10#${installed[i]}))
    return
  done
  [[ $candidate == *-followcat.* && $current == *-followcat.* ]] || return 0
  ((10#${wanted[4]} >= 10#${installed[4]}))
}

_hc_core_payload() {
  _hc_owned_root && [[ -f $HC_BINARY && ! -L $HC_BINARY && -O $HC_BINARY && -x $HC_BINARY ]]
}

_hc_core_ensure_links() {
  _hc_core_payload || return 1
  if ! _hc_owned_link; then
    mkdir -p -- "${HC_PUBLIC%/*}" || return
    [[ ! -e $HC_PUBLIC && ! -L $HC_PUBLIC ]] || return 1
    ln -s -- "$HC_ROOT/$HC_ENTRY" "$HC_PUBLIC" || return
  fi
  _hc_ensure_alias
}

_hc_core_installed_version() {
  _hc_core_payload || return 1
  if _hc_core_verified "$HC_BINARY"; then
    return 0
  fi
  # Pre-floating installations are not activated without a new verification.
  # Their native version still protects against a mistaken downgrade.
  local receipt sha legacy
  sha=$(_hc_sha "$HC_BINARY") || return
  legacy=$HC_ROOT/.legacy-$sha
  if [[ -f $legacy && ! -L $legacy && -O $legacy ]]; then
    REPLY=$(<"$legacy")
    _hc_core_version_valid "$REPLY"
    return
  fi
  for receipt in "$HC_ROOT"/.verified-*; do
    [[ -e $receipt || -L $receipt ]] && return 1
  done
  _santa_allows "$HC_BINARY" || return 1
  local actual
  actual=$("$HC_BINARY" --version) || return
  [[ $actual == 'hc '* ]] && _hc_core_version_valid "${actual#hc }" || return 1
  REPLY=${actual#hc }
}

_hc_core_resolve() {
  # Shdeps sources exists and install in the same update hook invocation.
  # Reuse its result rather than fetching a different version mid-install.
  if [[ ${_HC_CORE_LOOKED_UP:-} != "$1" ]]; then
    _HC_CORE_LOOKED_UP=$1
    _HC_CORE_LOOKUP_OK=0
    _hc_core_latest "$1" && _HC_CORE_LOOKUP_OK=1
  fi
  [[ $_HC_CORE_LOOKUP_OK == 1 ]]
}

exists() {
  _herdr_target || return 0
  local target=$REPLY current=''
  _hc_locations hc || return
  # Check/list/health should only inspect the usable local installation.
  [[ -n ${SHDEPS_UPDATE_TXN_ID:-} ]] || {
    _hc_installed && _hc_alias_present; return
  }
  _hc_core_installed_version && current=$REPLY
  _hc_core_payload && [[ -z $current ]] && return 1
  if ! _hc_core_resolve "$target"; then
    # An offline folder may deliberately omit Core. While online, install
    # reports metadata failures so a later update retries.
    [[ -n ${SHDEPS_RELEASE_DIR:-} ]] && _hc_installed && _hc_alias_present
    return
  fi
  if _hc_core_verified "$HC_BINARY" && [[ $REPLY == "$HC_PIN" && $HC_VERIFIED_ARCHIVE == "$HC_ARCHIVE_SHA" ]]; then
    _santa_allows "$HC_BINARY" || :
    _santa_open_window hc || :
    _hc_installed && _hc_alias_present
    return
  fi
  # A refusal must not trigger repeated downloads or a cron approval window.
  if _hc_core_verified "$HC_WAITING" && [[ $REPLY == "$HC_PIN" && $HC_VERIFIED_ARCHIVE == "$HC_ARCHIVE_SHA" ]] &&
    ! _santa_allows "$HC_WAITING"; then
    _santa_open_window hc || :
    _hc_installed && _hc_alias_present
    return
  fi
  [[ -n $current ]] && ! _hc_core_not_older "$HC_PIN" "$current" && _hc_installed && _hc_alias_present
}

version() {
  _herdr_target && _hc_locations hc && _hc_core_installed_version || return 1
  printf '%s\n' "$REPLY"
}

_hc_core_download() {
  local stage=$1 parent archive source native_root link
  if [[ $HC_PIN == *-followcat.* ]]; then
    # Existing Shdeps fallback pattern (eza): native release discovery,
    # asset choice, checksum and atomic archive publication. Keep its source
    # payload separate from the stable executable that live Core owns.
    _hc_own_root || return
    source=$HC_ROOT/fork-source
    # An older Shdeps would ignore the strict option. Its ordinary releases
    # remain usable, but a new Core candidate requires this verification gate.
    shdeps __api capability release-required-checksum-v1 >/dev/null 2>&1 || {
      shdeps_warn '  hc: update Shdeps before installing a new followcat release'
      return 1
    }
    # Shdeps' generic dotted version comparison omits fork revisions. Force
    # only this staging install after our exact-tag comparison found a change.
    SHDEPS_REINSTALL=1 SHDEPS_FORCE=1 SHDEPS_REQUIRE_RELEASE_CHECKSUM=1 \
      shdeps_github_release_install hc herdr-core followcat/herdr-core "$source" || return
    parent=$(shdeps_install_dir) || return
    native_root=${parent%/}/hc
    link=$(readlink "$source") || return
    [[ $link == "$native_root/"* && -d $native_root && ! -L $native_root && -O $native_root &&
      -f $native_root/.shdeps-release-layout && ! -L $native_root/.shdeps-release-layout &&
      $(<"$native_root/.shdeps-release-layout") == 'v1 archive' && -f $link && ! -L $link && -O $link ]] || return 1
    _hc_reports_version "$link" || return
    cp -- "$link" "$stage/program"
    return
  fi

  archive=$stage/release.tar.gz
  if [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
    source=${SHDEPS_RELEASE_DIR%/}/herdrdev/herdr-core/$HC_PIN/$HC_ASSET
    cp -- "$source" "$archive" || return
  else
    shdeps_curl -fsSL --no-netrc -H 'Authorization:' --output "$archive" "$HC_URL" || return
  fi
  _hc_sha_matches "$archive" "$HC_ARCHIVE_SHA" || {
    shdeps_warn '  hc: release archive checksum mismatch'
    return 1
  }
  tar -xOzf "$archive" herdr-core >"$stage/program"
}

install() (
  _herdr_target || return 0
  local target=$REPLY current='' stage executable sha old_sha receipt legacy='' allowed=0
  _hc_locations hc || return
  if [[ -e $HC_PUBLIC || -L $HC_PUBLIC ]] && ! _hc_owned_link; then
    shdeps_warn "  preserving unmanaged hc command: $HC_PUBLIC"
    return 1
  fi
  if [[ -e $HC_ROOT || -L $HC_ROOT ]] && ! _hc_owned_root; then
    shdeps_warn "  preserving unmanaged hc payload directory: $HC_ROOT"
    return 1
  fi
  _hc_core_installed_version && current=$REPLY
  if _hc_core_payload && [[ -z $current ]]; then
    shdeps_warn '  hc: could not establish the installed Core version; retaining the existing executable'
    return 1
  fi
  if ! _hc_core_resolve "$target"; then
    if _hc_core_payload && [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
      _hc_core_ensure_links
      return
    fi
    shdeps_warn '  hc: could not resolve latest release; retaining existing executable'
    return 1
  fi
  if [[ -n $current ]] && ! _hc_core_not_older "$HC_PIN" "$current"; then
    shdeps_warn "  hc: retaining newer installed version $current (selected $HC_PIN)"
    _hc_core_ensure_links
    return
  fi
  if _hc_core_verified "$HC_BINARY" && [[ $REPLY == "$HC_PIN" ]]; then
    [[ $HC_VERIFIED_ARCHIVE == "$HC_ARCHIVE_SHA" ]] || {
      shdeps_warn "  hc: published checksum changed for existing version $HC_PIN"
      return 1
    }
    _hc_core_ensure_links || return
    _santa_allows "$HC_BINARY" || :
    _santa_open_window hc || :
    return 0
  fi

  if [[ -n ${SHDEPS_RELEASE_DIR:-} ]] && _hc_core_payload; then
    # Offline packs can deliberately omit a running Core. Still repair the
    # public alias and keep the working installation in that case.
    local folder_asset
    if [[ $HC_PIN == *-followcat.* ]]; then
      folder_asset=${SHDEPS_RELEASE_DIR%/}/followcat/herdr-core/v$HC_PIN/herdr-core-$HC_PIN-linux-x86_64.tar.gz
    else
      folder_asset=${SHDEPS_RELEASE_DIR%/}/herdrdev/herdr-core/$HC_PIN/$HC_ASSET
    fi
    if [[ ! -e $folder_asset ]] &&
      ! { _hc_core_verified "$HC_WAITING" && [[ $REPLY == "$HC_PIN" && $HC_VERIFIED_ARCHIVE == "$HC_ARCHIVE_SHA" ]]; }; then
      _hc_core_ensure_links
      return
    fi
  fi

  umask 077
  mkdir -p -- "${HC_ROOT%/*}" || return
  stage=$(mktemp -d "${HC_ROOT%/*}/.hc-download.XXXXXX") || return
  trap 'rm -rf -- "$stage"' EXIT
  executable=$stage/program
  if _hc_core_verified "$HC_WAITING" && [[ $REPLY == "$HC_PIN" && $HC_VERIFIED_ARCHIVE == "$HC_ARCHIVE_SHA" ]]; then
    cp -- "$HC_WAITING" "$executable" || return
  else
    _hc_core_download "$stage" || return
  fi
  chmod 0755 "$executable" || return
  sha=$(_hc_sha "$executable") || return
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 1
  if [[ $current == "$HC_PIN" ]]; then
    # A legacy installation can acquire a receipt without replacing the
    # executable. Do not silently switch bytes behind an existing version.
    old_sha=$(_hc_sha "$HC_BINARY") || return
    [[ $old_sha == "$sha" ]] || {
      shdeps_warn "  hc: executable changed for existing version $HC_PIN"
      return 1
    }
  fi
  _santa_allows "$executable" || allowed=$?
  if ((allowed == 0)); then
    _hc_reports_version "$executable" || return 1
  fi
  _hc_own_root || return
  if [[ -n $current ]] && ! _hc_core_verified "$HC_BINARY"; then
    # During one-time migration, remember the old byte identity and observed
    # version before publishing a verified waiting build or a new receipt.
    # It never authorizes activation and survives an interrupted first swap.
    old_sha=$(_hc_sha "$HC_BINARY") || return
    legacy=$HC_ROOT/.legacy-$old_sha
    [[ ! -e $legacy && ! -L $legacy || -f $legacy && ! -L $legacy && -O $legacy ]] || return 1
    printf '%s\n' "$current" >"$stage/legacy" || return
    if [[ -f $legacy ]]; then
      cmp -s "$stage/legacy" "$legacy" || return 1
    else
      mv -f -- "$stage/legacy" "$legacy" || return
    fi
  fi
  receipt=$HC_ROOT/.verified-$sha
  [[ ! -e $receipt && ! -L $receipt || -f $receipt && ! -L $receipt && -O $receipt ]] || return 1
  printf 'hc %s %s\n' "$HC_PIN" "$HC_ARCHIVE_SHA" >"$stage/receipt" || return
  if [[ -f $receipt ]]; then
    cmp -s "$stage/receipt" "$receipt" || return 1
  else
    mv -f -- "$stage/receipt" "$receipt" || return
  fi
  if ((allowed)); then
    [[ ! -d $HC_WAITING && ! -L $HC_WAITING ]] && mv -f -- "$executable" "$HC_WAITING" || return
    if ((allowed == 2)); then
      _SANTA_REFUSED=$HC_WAITING
      _santa_open_window hc || :
      shdeps_warn "  hc $HC_PIN waits for Santa approval. SHA-256 $sha"
    fi
    _hc_core_payload && _hc_core_ensure_links
    return
  fi
  [[ ! -d $HC_BINARY && ! -L $HC_BINARY ]] || return 1
  # Only replace bytes after a complete receipt is available to the merge
  # hook. Equal-version legacy verification needs no binary replacement.
  if [[ $current != "$HC_PIN" ]]; then
    mv -f -- "$executable" "$HC_BINARY" || return
  fi
  [[ -z $legacy ]] || rm -f -- "$legacy"
  rm -f -- "$HC_WAITING"
  _hc_core_ensure_links
)

uninstall() {
  [[ $EUID != 0 ]] || return 0
  _hc_locations hc || return
  _hc_owned_root || return 0
  local parent native_root receipt
  parent=$(shdeps_install_dir) || return
  native_root=${parent%/}/hc
  if [[ -d $native_root && ! -L $native_root && -O $native_root &&
    -f $native_root/.shdeps-release-layout && ! -L $native_root/.shdeps-release-layout &&
    $(<"$native_root/.shdeps-release-layout") == 'v1 archive' ]]; then
    shdeps_unlink_extras hc || return
    rm -rf -- "$native_root" || return
  fi
  if [[ -L $HC_ROOT/fork-source && $(readlink "$HC_ROOT/fork-source") == "$native_root/"* ]]; then
    rm -f -- "$HC_ROOT/fork-source" || return
  fi
  # Like the eza custom release hook, clean the native helper's link ledger
  # when the custom dependency is pruned.
  if [[ -n ${SHDEPS_STATE_DIR:-} ]]; then
    rm -f -- "$SHDEPS_STATE_DIR/hc.binlinks" || return
  fi
  if _hc_owned_link; then rm -f -- "$HC_PUBLIC" || return; fi
  if _hc_owned_link "$HC_ALIAS"; then rm -f -- "$HC_ALIAS" || return; fi
  for receipt in "$HC_ROOT"/.verified-* "$HC_ROOT"/.legacy-*; do
    [[ -f $receipt && ! -L $receipt && -O $receipt && ${receipt##*/} =~ ^\.(verified|legacy)-[0-9a-f]{64}$ ]] || continue
    rm -f -- "$receipt" || return
  done
  rm -f -- "$HC_BINARY" "$HC_WAITING" "$HC_ROOT/.dotfiles-hc-build" || return
  rmdir -- "$HC_ROOT" 2>/dev/null || :
}
