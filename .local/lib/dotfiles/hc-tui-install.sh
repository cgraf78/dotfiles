# shellcheck shell=bash
# Floating hc-tui installation. Shdeps' native GitHub release installer
# follows the latest full cgraf78/hc-tui-builds release; there is no pin.
# hc-shared-install.sh supplies the managed path, launcher, and ownership
# helpers, so the public command keeps its configuration guard.

# Map a release tag to the version the program reports:
# v0.1.67-nav.3 -> 0.1.67+cgraf78.nav.3.
_hc_tui_reported() {
  [[ $1 =~ ^v([0-9]+\.[0-9]+\.[0-9]+)-([a-z0-9]+([.-][a-z0-9]+)*\.[1-9][0-9]*)$ ]] || return 1
  REPLY=${BASH_REMATCH[1]}+cgraf78.${BASH_REMATCH[2]}
  _hc_tui_version_valid "$REPLY"
}

_hc_tui_latest() {
  local root=https://github.com/cgraf78/hc-tui-builds/releases release redirect
  if [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
    release=$(jq -er 'first(.[] | select(.draft == false and .prerelease == false)) | .tag_name' \
      "$SHDEPS_RELEASE_DIR/cgraf78/hc-tui-builds/releases.json") || return 1
  else
    # As in the Core fork hook, avoid a REST request on every
    # current-version check. The native installer resolves and checks the
    # actual artifact when the exact release tag changes.
    redirect=$(shdeps_curl -fsS --no-location --no-netrc -H 'Authorization:' \
      -o /dev/null -w '%{redirect_url}' "$root/latest") || return 1
    release=${redirect#"$root/tag/"}
    [[ $redirect == "$root/tag/$release" ]] || return 1
  fi
  _hc_tui_reported "$release" || return 1
  HC_TAG=$release
  HC_PIN=$REPLY
}

# A single comparison policy also guards installation before replacing the
# executable, so an old release folder cannot downgrade the client. A
# delta rename at the same base is deliberate; within a delta, compare
# the revision numerically.
_hc_tui_not_older() {
  local candidate=$1 current=$2 i
  local -a wanted installed
  IFS=.+ read -r -a wanted <<<"$candidate"
  IFS=.+ read -r -a installed <<<"$current"
  for i in 0 1 2; do
    ((10#${wanted[i]} == 10#${installed[i]})) && continue
    ((10#${wanted[i]} > 10#${installed[i]}))
    return
  done
  # Fields: base(3) cgraf78 delta... revision. A renamed delta has no
  # mechanical order, so the selected latest release wins.
  [[ ${wanted[*]:3:${#wanted[@]}-4} == "${installed[*]:3:${#installed[@]}-4}" ]] || return 0
  ((10#${wanted[-1]} >= 10#${installed[-1]}))
}

_hc_tui_payload() {
  _hc_owned_root && [[ -f $HC_BINARY && ! -L $HC_BINARY && -O $HC_BINARY && -x $HC_BINARY ]]
}

_hc_tui_launcher_current() {
  [[ -f $HC_ROOT/launch && ! -L $HC_ROOT/launch && -x $HC_ROOT/launch ]] &&
    cmp -s "$_HC_LAUNCHER" "$HC_ROOT/launch"
}

_hc_tui_ensure_links() {
  _hc_tui_payload || return 1
  if ! _hc_tui_launcher_current; then
    local stage
    stage=$(mktemp -d "${HC_ROOT%/*}/.hc-tui-launch.XXXXXX") || return
    cp -- "$_HC_LAUNCHER" "$stage/launch" && chmod 0755 "$stage/launch" &&
      [[ ! -d $HC_ROOT/launch && ! -L $HC_ROOT/launch ]] &&
      mv -f -- "$stage/launch" "$HC_ROOT/launch"
    local rc=$?
    rm -rf -- "$stage"
    ((rc == 0)) || return 1
  fi
  _hc_ensure_public_link
}

_hc_tui_installed_version() {
  _hc_tui_payload || return 1
  if _hc_verified hc-tui "$HC_BINARY"; then
    return 0
  fi
  # Pre-floating installations are not activated without a new
  # verification. Their reported version still protects against a
  # mistaken downgrade.
  local receipt sha legacy
  sha=$(_hc_sha "$HC_BINARY") || return
  legacy=$HC_ROOT/.legacy-$sha
  if [[ -f $legacy && ! -L $legacy && -O $legacy ]]; then
    REPLY=$(<"$legacy")
    _hc_tui_version_valid "$REPLY"
    return
  fi
  for receipt in "$HC_ROOT"/.verified-*; do
    [[ -e $receipt || -L $receipt ]] && return 1
  done
  _santa_allows "$HC_BINARY" || return 1
  local actual
  actual=$("$HC_BINARY" --version) || return
  [[ $actual == 'hc-tui '* ]] && _hc_tui_version_valid "${actual#hc-tui }" || return 1
  REPLY=${actual#hc-tui }
}

_hc_tui_resolve() {
  # Shdeps sources exists and install in the same update hook invocation.
  # Reuse its result rather than fetching a different version mid-install.
  if [[ ${_HC_TUI_LOOKED_UP:-} != 1 ]]; then
    _HC_TUI_LOOKED_UP=1
    _HC_TUI_LOOKUP_OK=0
    _hc_tui_latest && _HC_TUI_LOOKUP_OK=1
  fi
  [[ $_HC_TUI_LOOKUP_OK == 1 ]]
}

# A verified waiting candidate is already downloaded and receipted, so
# it stays selectable when latest cannot resolve (an offline release
# folder that omits the client): approval can then install it without
# the network, and refusal still opens Santa's window.
_hc_tui_waiting_selected() {
  _hc_verified hc-tui "$HC_WAITING" || return 1
  HC_PIN=$REPLY
  HC_TAG=v${HC_PIN%%+*}-${HC_PIN#*+cgraf78.}
}

exists() {
  _herdr_target || return 0
  local current=''
  _hc_locations hc-tui || return
  # Check/list/health should only inspect the usable local installation.
  [[ -n ${SHDEPS_UPDATE_TXN_ID:-} ]] || {
    _hc_installed && _hc_tui_launcher_current
    return
  }
  _hc_tui_installed_version && current=$REPLY
  if ! _hc_tui_resolve; then
    # An offline folder may deliberately omit the client. While online,
    # install reports metadata failures so a later update retries. A
    # verified waiting candidate still counts either way.
    if _hc_tui_waiting_selected && [[ $HC_PIN != "$current" ]]; then
      if _santa_allows "$HC_WAITING"; then
        return 1
      fi
      _santa_open_window hc-tui || :
    fi
    [[ -n ${SHDEPS_RELEASE_DIR:-} ]] && _hc_installed && _hc_tui_launcher_current
    return
  fi
  # Latest moved past (or back from) a waiting candidate: it is no
  # longer selected, so it must not warn forever beside the installed
  # release. A later flip back downloads it again.
  if _hc_verified hc-tui "$HC_WAITING" && [[ $REPLY != "$HC_PIN" ]]; then
    rm -f -- "$HC_WAITING"
  fi
  if _hc_verified hc-tui "$HC_BINARY" && [[ $REPLY == "$HC_PIN" ]]; then
    _santa_allows "$HC_BINARY" || :
    _santa_open_window hc-tui || :
    _hc_installed && _hc_tui_launcher_current
    return
  fi
  # A refusal must not trigger repeated downloads or a cron approval window.
  if _hc_verified hc-tui "$HC_WAITING" && [[ $REPLY == "$HC_PIN" ]] &&
    ! _santa_allows "$HC_WAITING"; then
    _santa_open_window hc-tui || :
    _hc_installed && _hc_tui_launcher_current
    return
  fi
  # An unknowable legacy version needs install to reach the selected
  # release; a waiting refused candidate above already satisfied exists.
  _hc_tui_payload && [[ -z $current ]] && return 1
  [[ -n $current ]] && ! _hc_tui_not_older "$HC_PIN" "$current" &&
    _hc_installed && _hc_tui_launcher_current
}

version() {
  _herdr_target && _hc_locations hc-tui && _hc_tui_installed_version || return 1
  printf '%s\n' "$REPLY"
}

_hc_tui_download() {
  local stage=$1 parent source native_root link
  # Existing Shdeps fallback pattern (eza, Core fork): native release
  # discovery, asset choice, checksum and atomic archive publication.
  # Keep its source payload separate from the managed client path.
  _hc_own_root || return
  source=$HC_ROOT/builds-source
  # An older Shdeps would ignore the strict option. Its ordinary releases
  # remain usable, but a new client candidate requires this gate.
  shdeps __api capability release-required-checksum-v1 >/dev/null 2>&1 || {
    shdeps_warn '  hc-tui: update Shdeps before installing a new hc-tui-builds release'
    return 1
  }
  # Shdeps' generic dotted version comparison omits delta revisions.
  # Force only this staging install after our exact-tag comparison found
  # a change.
  SHDEPS_REINSTALL=1 SHDEPS_FORCE=1 SHDEPS_REQUIRE_RELEASE_CHECKSUM=1 \
    shdeps_github_release_install hc-tui hc-tui cgraf78/hc-tui-builds "$source" || return
  parent=$(shdeps_install_dir) || return
  native_root=${parent%/}/hc-tui
  link=$(readlink "$source") || return
  [[ $link == "$native_root/"* && -d $native_root && ! -L $native_root && -O $native_root &&
    -f $native_root/.shdeps-release-layout && ! -L $native_root/.shdeps-release-layout &&
    $(<"$native_root/.shdeps-release-layout") == 'v1 archive' && -f $link && ! -L $link && -O $link ]] || return 1
  # Do not execute the staged program here: Santa may refuse it, and the
  # receipt/waiting path must still publish. Install verifies the
  # reported version once Santa allows the exact bytes.
  cp -- "$link" "$stage/program"
}

install() (
  _herdr_target || return 0
  local target=$REPLY current='' stage executable sha old_sha legacy='' allowed=0
  _hc_locations hc-tui || return
  if [[ -e $HC_PUBLIC || -L $HC_PUBLIC ]] && ! _hc_owned_link; then
    # hc-tui also needs our wrapper, so even a matching unmanaged binary
    # must remain under its owner's control.
    shdeps_warn "  preserving unmanaged hc-tui command: $HC_PUBLIC"
    return 1
  fi
  if [[ -e $HC_ROOT || -L $HC_ROOT ]] && ! _hc_owned_root; then
    shdeps_warn "  preserving unmanaged hc-tui payload directory: $HC_ROOT"
    return 1
  fi
  _hc_tui_installed_version && current=$REPLY
  # An unknowable legacy version (no receipt, Santa refuses to run it)
  # does not strand the client: the selected latest release still
  # downloads, waits for Santa if refused, and installs when allowed.
  if ! _hc_tui_resolve; then
    if ! { _hc_tui_waiting_selected && [[ $HC_PIN != "$current" ]]; }; then
      if _hc_tui_payload && [[ -n ${SHDEPS_RELEASE_DIR:-} ]]; then
        _hc_tui_ensure_links
        return
      fi
      shdeps_warn '  hc-tui: could not resolve latest release; retaining existing executable'
      return 1
    fi
  fi
  if [[ -n $current ]] && ! _hc_tui_not_older "$HC_PIN" "$current"; then
    shdeps_warn "  hc-tui: retaining newer installed version $current (selected $HC_PIN)"
    _hc_tui_ensure_links
    return
  fi
  if _hc_verified hc-tui "$HC_BINARY" && [[ $REPLY == "$HC_PIN" ]]; then
    _hc_tui_ensure_links || return
    local allowed=0
    _santa_allows "$HC_BINARY" || allowed=$?
    if ((allowed == 2)); then
      _SANTA_REFUSED=$HC_BINARY
      local opened=0
      ! _santa_open_window hc-tui || opened=1
      _santa_advice "$opened"
      shdeps_warn "  hc-tui $HC_TAG waits: $REPLY. SHA-256 $(_hc_sha "$HC_BINARY")"
    fi
    return 0
  fi

  if [[ -n ${SHDEPS_RELEASE_DIR:-} ]] && _hc_tui_payload; then
    # Offline packs can deliberately omit the client. Still repair the
    # launcher and keep the working installation in that case.
    local triple folder_asset
    case $target in
      linux-*) triple="${target#linux-}-unknown-linux-musl" ;;
      macos-*) triple="${target#macos-}-apple-darwin" ;;
      *) return 1 ;;
    esac
    folder_asset=${SHDEPS_RELEASE_DIR%/}/cgraf78/hc-tui-builds/$HC_TAG/hc-tui-${HC_PIN%%+*}-$triple.tar.gz
    if [[ ! -e $folder_asset ]] &&
      ! { _hc_verified hc-tui "$HC_WAITING" && [[ $REPLY == "$HC_PIN" ]]; }; then
      _hc_tui_ensure_links
      return
    fi
  fi

  umask 077
  mkdir -p -- "${HC_ROOT%/*}" || return
  stage=$(mktemp -d "${HC_ROOT%/*}/.hc-download.XXXXXX") || return
  trap 'rm -rf -- "$stage"' EXIT
  executable=$stage/program
  if _hc_verified hc-tui "$HC_WAITING" && [[ $REPLY == "$HC_PIN" ]]; then
    cp -- "$HC_WAITING" "$executable" || return
  else
    _hc_tui_download "$stage" || return
  fi
  chmod 0755 "$executable" || return
  sha=$(_hc_sha "$executable") || return
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 1
  if [[ $current == "$HC_PIN" ]]; then
    # A legacy installation can acquire a receipt without replacing the
    # executable. Do not silently switch bytes behind an existing version.
    old_sha=$(_hc_sha "$HC_BINARY") || return
    [[ $old_sha == "$sha" ]] || {
      shdeps_warn "  hc-tui: executable changed for existing version $HC_PIN"
      return 1
    }
  fi
  _santa_allows "$executable" || allowed=$?
  if ((allowed == 0)); then
    _hc_reports_version "$executable" || return 1
  fi
  _hc_own_root || return
  if [[ -n $current ]] && ! _hc_verified hc-tui "$HC_BINARY"; then
    # During one-time migration, remember the old byte identity and
    # observed version before publishing a verified waiting build or a
    # new receipt. It never authorizes activation.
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
  _hc_publish_receipt "$executable" "hc-tui $HC_PIN -" "$stage" || return 1
  if ((allowed)); then
    # Shdeps shows a warning only without a plus sign, so name the tag.
    _hc_own_root && [[ ! -d $HC_WAITING && ! -L $HC_WAITING ]] && mv -f -- "$executable" "$HC_WAITING" || return
    if ((allowed == 2)); then
      # Its lasting place, not the one that goes when this ends.
      _SANTA_REFUSED=$HC_WAITING
      local opened=0
      ! _santa_open_window hc-tui || opened=1
      _santa_advice "$opened"
      shdeps_warn "  hc-tui $HC_TAG waits: $REPLY. SHA-256 $sha"
    elif ! _hc_installed; then
      shdeps_warn "  hc-tui $HC_TAG waits, since Santa gave no answer. The next update asks again"
    fi
    # Without an installed one, the tool is missing until then.
    _hc_tui_payload && _hc_tui_ensure_links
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
  _hc_tui_ensure_links
)

uninstall() {
  [[ $EUID != 0 ]] || return 0
  _hc_locations hc-tui || return
  _hc_owned_root || return 0
  _hc_uninstall_staging hc-tui "$HC_ROOT/builds-source" || return
  _hc_uninstall_managed || return
  rm -f -- "$HC_ROOT/launch" || return
  [[ ! -L $HC_ROOT/active ]] || return 1
  if [[ -d $HC_ROOT/active && ! -L $HC_ROOT/active ]]; then
    rm -f -- "$HC_ROOT/active/hc-tui" || return
    rmdir -- "$HC_ROOT/active" || return
  fi
  # Retain ownership if cleanup cannot finish, so the next installation
  # can recover from an interrupted activation or uninstall.
  rm -f -- "$HC_ROOT/.dotfiles-hc-build" || return
  rmdir -- "$HC_ROOT" 2>/dev/null || :
}
