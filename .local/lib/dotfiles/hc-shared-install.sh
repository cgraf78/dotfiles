# shellcheck shell=bash
# Shared managed paths and ownership for the floating hc and hc-tui
# installers (hc-core-install.sh and hc-tui-install.sh). Neither tool is
# pinned: Shdeps follows the latest release of its selected channel.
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
  # The selected program while Santa does not allow it. The installed one
  # goes on running.
  _hc_waiting "$HC_BINARY"
  HC_WAITING=$REPLY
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

_hc_ensure_public_link() {
  _hc_owned_link && return 0
  mkdir -p -- "${HC_PUBLIC%/*}" || return
  [[ ! -e $HC_PUBLIC && ! -L $HC_PUBLIC ]] || return 1
  ln -s -- "$HC_ROOT/$HC_ENTRY" "$HC_PUBLIC"
}

_hc_reports_version() {
  local actual
  actual=$("$1" --version 2>/dev/null) || return
  [[ $actual == "$HC_NAME $HC_PIN" ]]
}

# Whether a managed program is installed, whatever its version.
_hc_installed() {
  _hc_owned_root && _hc_owned_link && [[ -f $HC_BINARY && ! -L $HC_BINARY && -x $HC_BINARY ]]
}

# Create the folder of this tool, if it is not there, with the mark that it
# is ours.
_hc_own_root() {
  _hc_owned_root && return
  mkdir -m 0700 -- "$HC_ROOT" || return
  if ! printf '%s\n' "$HC_NAME" >"$HC_ROOT/.dotfiles-hc-build"; then
    rm -f -- "$HC_ROOT/.dotfiles-hc-build"
    rmdir -- "$HC_ROOT" 2>/dev/null || :
    return 1
  fi
}

# Keep program $1, whose receipt is published, until Santa allows it.
_hc_keep_waiting() {
  local folder=${HC_WAITING%/*}
  [[ -d $folder || -L $folder ]] || mkdir -m 0700 -- "$folder" || return
  [[ -d $folder && ! -L $folder && -O $folder && ! -d $HC_WAITING && ! -L $HC_WAITING ]] || return 1
  mv -f -- "$1" "$HC_WAITING"
}

_hc_drop_waiting() {
  local folder=${HC_WAITING%/*}
  [[ -d $folder && ! -L $folder ]] || return 0
  rm -f -- "$HC_WAITING" || return
  # Something else in there is not ours, and is no reason to fail.
  rmdir -- "$folder" 2>/dev/null || :
}

# An update before January 2027 kept it as the file `waiting`, and that was the name in
# Santa's window. Go on with that one, unless its receipt is gone or one waits under the new name.
_hc_adopt_waiting() {
  local old=$HC_ROOT/waiting
  [[ -f $old || -L $old ]] && _hc_owned_root || return 0
  if ! _hc_verified "$HC_NAME" "$HC_WAITING" && _hc_verified "$HC_NAME" "$old"; then
    _hc_keep_waiting "$old"
  else
    rm -f -- "$old"
  fi
}

# Publish the verified-version receipt for exact bytes before they replace
# the executable, so an interrupted update can identify either program
# without guessing its provenance. $1 is the executable, $2 the receipt
# body. Refuses a conflicting receipt for the same bytes.
_hc_publish_receipt() {
  local sha receipt stage=$3
  sha=$(_hc_sha "$1") || return
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 1
  receipt=$HC_ROOT/.verified-$sha
  [[ ! -e $receipt && ! -L $receipt || -f $receipt && ! -L $receipt && -O $receipt ]] || return 1
  printf '%s\n' "$2" >"$stage/receipt" || return
  if [[ -f $receipt ]]; then
    cmp -s "$stage/receipt" "$receipt"
  else
    mv -f -- "$stage/receipt" "$receipt"
  fi
}

# Remove the native Shdeps staging root and link ledger a floating
# installer created under its dependency name, plus its staging link.
# $1 is the dependency name, $2 the staging link inside the managed root.
_hc_uninstall_staging() {
  local parent native_root
  parent=$(shdeps_install_dir) || return
  native_root=${parent%/}/$1
  if [[ -d $native_root && ! -L $native_root && -O $native_root &&
    -f $native_root/.shdeps-release-layout && ! -L $native_root/.shdeps-release-layout &&
    $(<"$native_root/.shdeps-release-layout") == 'v1 archive' ]]; then
    shdeps_unlink_extras "$1" || return
    rm -rf -- "$native_root" || return
  fi
  if [[ -L $2 && $(readlink "$2") == "$native_root/"* ]]; then
    rm -f -- "$2" || return
  fi
  # Like the eza custom release hook, clean the native helper's link ledger
  # when the custom dependency is pruned.
  if [[ -n ${SHDEPS_STATE_DIR:-} ]]; then
    rm -f -- "$SHDEPS_STATE_DIR/$1.binlinks" || return
  fi
}

# Remove receipts and the managed program, retaining ownership if cleanup
# cannot finish so the next installation can recover.
_hc_uninstall_managed() {
  local receipt
  if _hc_owned_link; then rm -f -- "$HC_PUBLIC" || return; fi
  if [[ -n $HC_ALIAS ]] && _hc_owned_link "$HC_ALIAS"; then
    rm -f -- "$HC_ALIAS" || return
  fi
  for receipt in "$HC_ROOT"/.verified-* "$HC_ROOT"/.legacy-*; do
    [[ -f $receipt && ! -L $receipt && -O $receipt && ${receipt##*/} =~ ^\.(verified|legacy)-[0-9a-f]{64}$ ]] || continue
    rm -f -- "$receipt" || return
  done
  rm -f -- "$HC_BINARY" "$HC_ROOT/waiting" && _hc_drop_waiting
}
