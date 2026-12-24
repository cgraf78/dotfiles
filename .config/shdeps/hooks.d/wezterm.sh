# shellcheck shell=bash
# Install the reviewed WezTerm snapshot for this desktop target. The binary
# pin lives here on every platform, including the Windows build deployed
# from WSL; the merge hook owns only the Windows-side config copy.

_wezterm_lock() {
  printf '%s\n' "${BASH_SOURCE[0]%/*}/wezterm-build.lock"
}

_wezterm_os_release() {
  local ID='' VERSION_ID=''
  if [[ -r /etc/os-release ]]; then
    # shellcheck source=/dev/null
    . /etc/os-release
  fi
  printf '%s|%s\n' "$ID" "$VERSION_ID"
}

_wezterm_skip() {
  [[ -n "${CI:-}" ]] || case "$1" in
    macos) return 1 ;;
    linux) [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]] ;;
    # WSL deploys the pinned Windows build; only x86_64 has a pin target.
    wsl) [[ $(uname -m) != x86_64 && $(uname -m) != amd64 ]] ;;
    *) return 0 ;;
  esac
}

_wezterm_target() {
  local os=$1 arch release distro revision
  case "$(uname -m)" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  if [[ $os == macos ]]; then
    printf 'macos\n'
    return
  fi
  if [[ $os == wsl ]]; then
    printf 'windows-%s\n' "$arch"
    return
  fi
  release=$(_wezterm_os_release)
  distro=${release%%|*}
  revision=${release#*|}
  case "$distro" in
    centos | rhel | rocky | almalinux)
      distro=centos
      revision=${revision%%.*}
      ;;
  esac
  printf '%s%s-%s\n' "$distro" "$revision" "$arch"
}

# Callers declare the outputs locally. An RPM target can have several files
# but all of them must come from the same executable build.
_wezterm_pin() {
  local target=$1 row version digest url extra lock previous
  lock=$(_wezterm_lock)
  [[ -r $lock ]] || return 1
  while read -r row version digest url extra; do
    [[ $row == "$target" ]] || continue
    [[ $version =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$ &&
      $digest =~ ^[0-9a-f]{64}$ &&
      $url == https://*/* && ${url##*/} =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ &&
      -z $extra && (-z $expected || $expected == "$version") ]] || return 1
    for previous in ${urls[@]+"${urls[@]}"}; do
      [[ ${previous##*/} != "${url##*/}" ]] || return 1
    done
    expected=$version
    urls+=("$url")
    digests+=("$digest")
  done <"$lock"
  [[ -n $expected ]]
}

_wezterm_rpm_names() {
  printf '%s\n' 'wezterm wezterm-common wezterm-gui wezterm-mux-server'
}

_wezterm_packages() {
  local os=$1 manager=$2 target=$3 name url
  if [[ $os == macos || $os == wsl ]]; then
    [[ ${#urls[@]} -eq 1 && ${urls[0]} == *.zip ]]
    return
  fi
  case "$manager" in
    apt) [[ ${#urls[@]} -eq 1 && ${urls[0]} == *.deb ]] ;;
    dnf)
      local names=() missing
      read -r -a names <<<"$(_wezterm_rpm_names)"
      [[ ${#urls[@]} -eq ${#names[@]} ]] || return 1
      for name in "${names[@]}"; do
        missing=1
        for url in "${urls[@]}"; do
          if [[ ${url##*/} == "$name-nightly-${target%-x86_64}.rpm" ]]; then
            missing=0
            break
          fi
        done
        ((missing == 0)) || return 1
      done
      ;;
    pacman)
      [[ ${#urls[@]} -eq 2 && -n $(_wezterm_arch_archive) ]] || return 1
      local archive
      archive=$(_wezterm_arch_archive)
      [[ ${urls[0]##*/} == "$archive.sig" || ${urls[1]##*/} == "$archive.sig" ]]
      ;;
    *) return 1 ;;
  esac
}

_wezterm_arch_archive() {
  local url
  for url in "${urls[@]}"; do
    if [[ ${url##*/} == wezterm-*-x86_64.pkg.tar.zst ]]; then
      printf '%s\n' "${url##*/}"
      return
    fi
  done
  return 1
}

_wezterm_rpm_current() {
  # The metapackage doesn't require matching component versions. Check each
  # package because even a current CLI can coexist with an older GUI or mux.
  local target=$1 expected=$2 names=() installed version
  read -r -a names <<<"$(_wezterm_rpm_names)"
  version=${expected//-/_}-1.${target%-x86_64}
  installed=$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' "${names[@]}") || return 1
  [[ $installed == "$(printf '%s\n' "$version" "$version" "$version" "$version")" ]]
}

_wezterm_native_current() {
  local manager=$1 target=$2 expected=$3 archive version
  case "$manager" in
    apt)
      [[ $(dpkg-query -W -f='${db:Status-Status}\t${Version}\n' wezterm-nightly) == "installed"$'\t'"$expected" ]]
      ;;
    dnf) _wezterm_rpm_current "$target" "$expected" ;;
    pacman)
      archive=$(_wezterm_arch_archive) || return 1
      version=${archive#wezterm-}
      [[ $(pacman -Q wezterm) == "wezterm ${version%-x86_64.pkg.tar.zst}" ]]
      ;;
  esac
}

_wezterm_app() {
  printf '%s/Applications/WezTerm.app\n' "$HOME"
}

_wezterm_payload() {
  local install_dir
  install_dir=$(shdeps_install_dir) || return 1
  printf '%s/wezterm/%s-%s/WezTerm.app\n' "$install_dir" "$1" "$2"
}

_wezterm_matching_app() {
  # A repair may replace the active bundle without overwriting the damaged
  # one at the original path. Both locations encode the same pinned build.
  case "$1" in
    "$2" | "${2%/*}".repair.????????/WezTerm.app) return 0 ;;
    *) return 1 ;;
  esac
}

_wezterm_owns_app() {
  local link=$1 root=$2 relative
  [[ $link == "$root/"* ]] || return 1
  relative=${link#"$root/"}
  [[ $relative =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}-[0-9a-f]{64}(\.repair\.[a-zA-Z0-9]{8})?/WezTerm\.app$ ]]
}

_wezterm_cli_script() {
  # WezTerm uses its executable's directory to locate wezterm-gui. Invoking
  # the bundle binary through a bare symlink can make it look in the bin dir.
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'exec "$HOME/Applications/WezTerm.app/Contents/MacOS/wezterm" "$@"'
}

_wezterm_owns_cli() {
  [[ -f $1 && ! -L $1 && $(<"$1") == "$(_wezterm_cli_script)" ]]
}

_wezterm_cli_available() {
  [[ ! -e $1 && ! -L $1 ]] || _wezterm_owns_cli "$1" ||
    [[ $(readlink "$1") == "$2/Contents/MacOS/wezterm" ]]
}

_wezterm_app_link() {
  if [[ -L $1 ]]; then
    readlink "$1"
  elif [[ -e $1 ]]; then
    return 1
  fi
}

_wezterm_version() {
  local result name=${1##*/}
  result=$("$1" --version 2>/dev/null) || return 1
  # The Windows CLI is wezterm.exe but still reports "wezterm <version>".
  [[ $result == "${name%.exe} "* ]] || return 1
  printf '%s\n' "${result#* }"
}

version() {
  local os root
  os=$(shdeps_platform) || return 1
  if [[ $os == macos ]]; then
    _wezterm_version "$(_wezterm_app)/Contents/MacOS/wezterm"
  elif [[ $os == wsl ]]; then
    root=$(_wezterm_windows_root read) || return 1
    _wezterm_version "$root/current/wezterm.exe"
  else
    _wezterm_version /usr/bin/wezterm
  fi
}

exists() {
  local os manager='' target expected='' urls=() digests=() root=''
  os=$(shdeps_platform) || return 1
  _wezterm_skip "$os" && return 0
  if [[ $os == wsl ]]; then
    # An unpaired account (root, a secondary user) does not own the Windows
    # profile; skip quietly like a headless host instead of failing every
    # update or racing the paired account's deployment.
    root=$(_wezterm_windows_root) || {
      (($? == 2)) && return 0
      return 1
    }
  fi
  target=$(_wezterm_target "$os") || return 1
  _wezterm_pin "$target" || return 1
  [[ $os == linux ]] && { manager=$(shdeps_pkg_mgr) || return 1; }
  _wezterm_packages "$os" "$manager" "$target" || return 1
  if [[ $os == wsl ]]; then
    _wezterm_windows_current "$root" "$expected" "${digests[0]}"
  elif [[ $os == macos ]]; then
    local app bin_dir payload linked
    app=$(_wezterm_app)
    bin_dir=$(shdeps_bin_dir) || return 1
    payload=$(_wezterm_payload "$expected" "${digests[0]}") || return 1
    linked=$(_wezterm_app_link "$app") || return 1
    _wezterm_matching_app "$linked" "$payload" || return 1
    [[ -x $bin_dir/wezterm ]] || return 1
    _wezterm_owns_cli "$bin_dir/wezterm" || return 1
    _wezterm_valid_app "$app" "$expected" 2>/dev/null
  else
    _wezterm_native_current "$manager" "$target" "$expected" || return 1
    [[ $(version) == "$expected" ]] || return 1
    # The GUI handles --version before initializing its build ID. Native
    # package metadata identifies the GUI; --help checks it can load without
    # opening a window.
    /usr/bin/wezterm-gui --help >/dev/null 2>&1
  fi
}

_wezterm_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# Unfinished downloads, one per archive digest.
_wezterm_downloads() {
  printf '%s/shdeps-wezterm\n' "${XDG_CACHE_HOME:-$HOME/.cache}"
}

_wezterm_fetch() {
  local url=$1 checksum=$2 destination=$3 downloads partial rc=0
  downloads=$(_wezterm_downloads)
  partial=$downloads/$checksum
  mkdir -p "$downloads" || return 1
  # The archive is about 100 MB. On a slow connection Shdeps kills this hook at
  # its time limit, so continue what an earlier run got instead of starting over.
  if [[ ! -f $partial || $(_wezterm_sha256 "$partial") != "$checksum" ]]; then
    # Curl only suppresses .curlrc when --disable is its first argument. Use
    # the usual Shdeps timeouts without inheriting credentials or TLS settings.
    curl --disable --connect-timeout 10 --speed-limit 1024 --speed-time 60 --retry 3 \
      -fsSL --proto '=https' --proto-redir '=https' --no-netrc --continue-at - \
      -H 'Authorization:' "$url" -o "$partial" || rc=$?
    if ((rc)); then
      # The server refused to continue this file (22 also covers other HTTP
      # errors), so it must not block the next run.
      case $rc in 22 | 33 | 36) rm -f -- "$partial" ;; esac
      shdeps_warn "  warning: could not download pinned WezTerm archive: $url"
      return 1
    fi
  fi
  # Refuse any payload that does not match the reviewed snapshot, even if
  # the release URL and executable version appear unchanged.
  if [[ $(_wezterm_sha256 "$partial") != "$checksum" ]]; then
    rm -f -- "$partial"
    shdeps_warn "  warning: WezTerm archive checksum differs from its pin: $url"
    return 1
  fi
  # The cached file stays until the install succeeds: a kill or failure before
  # that must not cost the download, nor the other files of an RPM set.
  ln -f -- "$partial" "$destination" 2>/dev/null || cp -- "$partial" "$destination"
}

# Keep the existing system app available when adopting the pin. Both the CLI
# and Finder shortcut follow one symlink switched on the Applications volume.
_wezterm_valid_app() {
  local app=$1 expected=$2
  [[ -x $app/Contents/MacOS/wezterm-gui && -x $app/Contents/MacOS/wezterm ]] &&
    codesign --verify --deep --strict "$app" &&
    [[ $(_wezterm_version "$app/Contents/MacOS/wezterm") == "$expected" ]] &&
    # Security software can allow the CLI and still block the app, which is
    # another binary. Start it too: --version opens no window.
    "$app/Contents/MacOS/wezterm-gui" --version >/dev/null 2>&1
}

_wezterm_macos() (
  local archive=$1 expected=$2 checksum=$3
  local app bin_dir root staged bundle target cli scratch='' cli_stage='' repair=''
  local before after cli_created=0
  app=$(_wezterm_app)
  bin_dir=$(shdeps_bin_dir) || return 1
  cli=$bin_dir/wezterm
  target=$(_wezterm_payload "$expected" "$checksum") || return 1
  root=${target%/*/*}

  if ! before=$(_wezterm_app_link "$app") || { [[ -n $before ]] && ! _wezterm_owns_app "$before" "$root"; }; then
    shdeps_warn "  warning: preserving an unmanaged WezTerm app at $app"
    return 1
  fi
  if ! _wezterm_cli_available "$cli" "$app"; then
    shdeps_warn "  warning: preserving an unmanaged WezTerm command at $cli"
    return 1
  fi
  [[ ! -L $root && ! -L ${target%/*} && ! -L $target ]] || return 1
  mkdir -p "${app%/*}" "$bin_dir" "${target%/*}" || return 1
  staged=$(mktemp -d "$root/.stage.XXXXXXXX") || return 1
  trap 'rm -rf -- "$staged"; [[ -z $scratch ]] || rm -rf -- "$scratch"; [[ -z $cli_stage ]] || rm -f -- "$cli_stage"; [[ -z $repair ]] || rm -rf -- "$repair"' EXIT
  if _wezterm_matching_app "$before" "$target" && _wezterm_valid_app "$before" "$expected" 2>/dev/null; then
    target=$before
  elif ! _wezterm_valid_app "$target" "$expected" 2>/dev/null; then
    ditto -x -k "$archive" "$staged" || return 1
    local bundles=("$staged"/WezTerm-macos-*/WezTerm.app)
    [[ ${#bundles[@]} -eq 1 && -d "${bundles[0]}" ]] || return 1
    bundle=${bundles[0]}
    if ! _wezterm_valid_app "$bundle" "$expected"; then
      shdeps_warn '  warning: kept the current WezTerm app: the new one is damaged or not allowed to run on this Mac'
      return 1
    fi
    # When the leaf is damaged, publish a separate validated generation so
    # the active link switches in one operation and never sees a partial app.
    if [[ -e $target ]]; then
      repair=$(mktemp -d "${target%/*}.repair.XXXXXXXX") || return 1
      target=$repair/WezTerm.app
    fi
    mv -- "$bundle" "$target" || return 1
  fi
  scratch=$(mktemp -d "${app%/*}/.wezterm-link.XXXXXXXX") || return 1
  ln -s "$target" "$scratch/WezTerm.app" || return 1

  # Recheck public paths after verification, which gives other installers
  # time to create an app or command that was absent during the first check.
  after=$(_wezterm_app_link "$app") || return 1
  [[ $after == "$before" ]] || return 1
  if ! _wezterm_owns_cli "$cli" || [[ ! -x $cli ]]; then
    cli_stage=$(mktemp "$bin_dir/.wezterm.XXXXXXXX") || return 1
    _wezterm_cli_script >"$cli_stage" && chmod 0755 "$cli_stage" || return 1
    _wezterm_cli_available "$cli" "$app" || return 1
    [[ -e $cli || -L $cli ]] || cli_created=1
    mv -fh -- "$cli_stage" "$cli" || return 1
  fi
  # BSD mv -h replaces the app symlink instead of following its destination.
  if ! after=$(_wezterm_app_link "$app") || [[ $after != "$before" ]] ||
    ! mv -fh -- "$scratch/WezTerm.app" "$app"; then
    if ((cli_created)) && _wezterm_owns_cli "$cli"; then rm -f -- "$cli"; fi
    return 1
  fi
  repair=''
)

# Windows build deployed from WSL. Layout under
# %LOCALAPPDATA%\Programs\WezTerm (per-user, no admin):
#
#   <version>\        one unpacked pinned build, never modified in place
#                     (a repair generation is <version>.repair.XXXXXXXX)
#   current           NTFS junction to the active version directory
#   current.version   marker: "<version> <sha256> <dirname>"
#
# Launch path is current\wezterm-gui.exe; the Start Menu shortcut points
# there, so it survives version swaps. A junction is the pointer because
# creating one needs no admin rights or Developer Mode, unlike an NTFS
# symlink made from WSL, which Windows may not follow. PowerShell interop
# creates and removes it: drvfs symlink creation does not reliably produce
# a reparse point Windows follows. Junction replacement is
# remove-then-create, so `current` is briefly absent during a swap;
# already-running processes keep their resolved version directory, and
# the previous version directory is kept for rollback until a later
# successful swap prunes it.

# Resolve the deployment root through the shared Windows helpers so the
# account-pairing guard and %LOCALAPPDATA% discovery match the merge
# hook. "read" skips the pairing guard for version reporting.
# Return 2 only for the unpaired-account skip; every other failure
# (helpers missing, interop broken, %LOCALAPPDATA% unresolvable) is 1,
# so callers never report converged over a deployment that cannot run.
# The root resolver runs in a command-substitution subshell, so helpers
# it sources do not survive into the caller; every entry point that
# needs windows.sh sources it itself.
_wezterm_windows_helpers() {
  if ! declare -F dot_wsl_writable_local_appdata >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$HOME/.local/lib/dotfiles/windows.sh" || return 1
  fi
  declare -F dot_wsl_writable_local_appdata >/dev/null 2>&1
}

_wezterm_windows_root() {
  _wezterm_windows_helpers || return 1
  if [[ ${1:-} == read ]]; then
    dot_wsl_local_appdata || return 1
  else
    dot_wsl_is_paired_windows_account || return 2
    dot_wsl_local_appdata || return 1
  fi
  printf '%s/Programs/WezTerm\n' "$REPLY"
}

# Print "<version> <digest> <dirname>" from the marker, or fail when it is
# absent or malformed. The dirname is validated so a tampered marker can
# never aim pruning or rollback outside the deployment root.
_wezterm_windows_marker() {
  local root=$1 version='' digest='' dirname='' extra=''
  [[ -f $root/current.version && ! -L $root/current.version ]] || return 1
  read -r version digest dirname extra <"$root/current.version" || return 1
  [[ $version =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$ &&
    $digest =~ ^[0-9a-f]{64}$ && -z $extra ]] || return 1
  [[ $dirname == "$version" ||
    $dirname =~ ^$version\.repair\.[a-zA-Z0-9]{8}$ ]] || return 1
  printf '%s %s %s\n' "$version" "$digest" "$dirname"
}

_wezterm_windows_valid_dir() {
  local dir=$1 expected=$2
  [[ -f $dir/wezterm.exe && -f $dir/wezterm-gui.exe ]] &&
    [[ $(_wezterm_version "$dir/wezterm.exe") == "$expected" ]] &&
    # The GUI is a separate binary; --version opens no window but proves
    # it loads. Its reported version is a placeholder, so only the exit
    # status is meaningful here.
    "$dir/wezterm-gui.exe" --version >/dev/null 2>&1
}

_wezterm_windows_current() {
  local root=$1 expected=$2 digest=$3 marker dirname link_target
  marker=$(_wezterm_windows_marker "$root") || return 1
  [[ $marker == "$expected $digest "* ]] || return 1
  dirname=${marker##* }
  # When drvfs presents the junction as a symlink, tie it to the marker:
  # a repointed `current` is not converged just because its exe reports
  # the pinned version.
  if [[ -L $root/current ]]; then
    link_target=$(readlink "$root/current") || return 1
    [[ ${link_target##*/} == "$dirname" ]] || return 1
  fi
  _wezterm_windows_valid_dir "$root/current" "$expected"
}

# Extract with Python's zipfile: unzip is not guaranteed on a WSL distro,
# and every member is validated before anything is written, so a crafted
# archive cannot escape the staging directory through absolute paths,
# ".." components, drive prefixes, or symlink entries.
_wezterm_windows_unzip() {
  command -v python3 >/dev/null 2>&1 || {
    shdeps_warn '  warning: python3 is required to unpack the Windows WezTerm build'
    return 1
  }
  python3 - "$1" "$2" <<'PYTHON'
import os
import sys
import zipfile

archive, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(archive) as bundle:
    members = []
    for info in bundle.infolist():
        name = info.filename.replace("\\", "/")
        parts = [part for part in name.split("/") if part not in ("", ".")]
        if (
            name.startswith("/")
            or ".." in parts
            or (parts and ":" in parts[0])
            or (info.external_attr >> 16) & 0o170000 == 0o120000
        ):
            sys.exit("unsafe path in WezTerm archive: " + info.filename)
        if parts:
            members.append((info, parts))
    for info, parts in members:
        target = os.path.join(dest, *parts)
        if info.is_dir():
            os.makedirs(target, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with bundle.open(info) as source, open(target, "wb") as sink:
            while True:
                chunk = source.read(1024 * 1024)
                if not chunk:
                    break
                sink.write(chunk)
        # Staged executables are run for validation before publication;
        # NTFS ignores the mode once the tree is copied over.
        if parts[-1].lower().endswith(".exe"):
            os.chmod(target, 0o755)
PYTHON
}

_wezterm_ps_quote() {
  local value=$1
  printf "'%s'" "${value//\'/\'\'}"
}

# Run one PowerShell script through WSL interop. Only the System32
# PowerShell is trusted, mirroring the System32 cmd.exe policy in
# windows.sh: PATH inside WSL can carry stale or fake Windows shims.
_wezterm_windows_powershell() {
  local script=$1 powershell=''
  if command -v wslpath >/dev/null 2>&1; then
    powershell=$(wslpath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' 2>/dev/null) || powershell=''
  fi
  [[ -n $powershell && -x $powershell ]] || return 1
  "$powershell" -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -Command "$script" </dev/null >/dev/null 2>&1
}

# Point `current` at a version directory. Directory.Delete on a junction
# removes only the link; on a real non-empty directory it throws, which
# preserves an unmanaged install instead of replacing it.
_wezterm_windows_junction() {
  local root=$1 dirname=$2 win_root win_target
  win_root=$(wslpath -w "$root") || return 1
  win_target=$(wslpath -w "$root/$dirname") || return 1
  _wezterm_windows_powershell "
    \$ErrorActionPreference = 'Stop'
    \$link = $(_wezterm_ps_quote "$win_root\\current")
    \$target = $(_wezterm_ps_quote "$win_target")
    \$item = Get-Item -LiteralPath \$link -Force -ErrorAction SilentlyContinue
    if (\$item) {
      if (-not (\$item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
          (Get-ChildItem -LiteralPath \$link -Force)) {
        throw ('refusing to replace non-empty directory ' + \$link)
      }
      [IO.Directory]::Delete(\$link)
    }
    New-Item -ItemType Junction -Path \$link -Target \$target | Out-Null
  "
}

# Best-effort Start Menu shortcut to the stable launch path. Failure is a
# warning, not an install failure: the deployment is usable by path, and
# requiring the shortcut would make exists() reinstall forever on a host
# where shortcut creation is blocked.
_wezterm_windows_shortcut() {
  local root=$1 appdata win_root win_link
  _wezterm_windows_helpers || return 1
  _dot_windows_env_path APPDATA || return 1
  appdata=$REPLY
  win_root=$(wslpath -w "$root") || return 1
  win_link=$(wslpath -w "$appdata/Microsoft/Windows/Start Menu/Programs/WezTerm.lnk") || return 1
  mkdir -p "$appdata/Microsoft/Windows/Start Menu/Programs" || return 1
  _wezterm_windows_powershell "
    \$ErrorActionPreference = 'Stop'
    \$shell = New-Object -ComObject WScript.Shell
    \$shortcut = \$shell.CreateShortcut($(_wezterm_ps_quote "$win_link"))
    \$shortcut.TargetPath = $(_wezterm_ps_quote "$win_root\\current\\wezterm-gui.exe")
    \$shortcut.WorkingDirectory = $(_wezterm_ps_quote "$win_root\\current")
    \$shortcut.Save()
  "
}

# Remove version directories other than the active and previous ones.
# Best-effort: a still-running old build can lock its executables, and a
# leftover directory must not fail an otherwise converged install.
_wezterm_windows_prune() {
  local root=$1 keep_current=$2 keep_previous=$3 entry name
  for entry in "$root"/*; do
    [[ -d $entry && ! -L $entry ]] || continue
    name=${entry##*/}
    [[ $name =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}(\.repair\.[a-zA-Z0-9]{8}|\.invalid\.[0-9]{14})?$ ]] || continue
    [[ $name == "$keep_current" || $name == "$keep_previous" ]] && continue
    rm -rf -- "$entry" 2>/dev/null ||
      shdeps_warn "  warning: could not prune old WezTerm build $entry"
  done
}

# Refuse to claim a deployment root we did not create: with no marker of
# ours, adopt only an absent/empty directory or one holding nothing but
# our own layout. Checked before downloading so an unmanaged install
# costs no fetch.
_wezterm_windows_adoptable() {
  local root=$1 entry name
  if [[ -e $root && ! -d $root ]]; then
    shdeps_warn "  warning: preserving unmanaged WezTerm path at $root"
    return 1
  fi
  _wezterm_windows_marker "$root" >/dev/null && return 0
  [[ -d $root ]] || return 0
  for entry in "$root"/* "$root"/.[!.]*; do
    [[ -e $entry || -L $entry ]] || continue
    name=${entry##*/}
    case $name in
      current | current.version | .stage.* | .current.version.*) ;;
      *)
        [[ $name =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}(\.repair\.[a-zA-Z0-9]{8}|\.invalid\.[0-9]{14})?$ ]] || {
          shdeps_warn "  warning: preserving unmanaged WezTerm install at $root"
          return 1
        }
        ;;
    esac
  done
  if [[ -d $root/current && ! -L $root/current ]] &&
    [[ -n $(ls -A "$root/current" 2>/dev/null) ]]; then
    shdeps_warn "  warning: preserving unmanaged WezTerm install at $root/current"
    return 1
  fi
}

_wezterm_windows() (
  local archive=$1 expected=$2 digest=$3 root=$4
  local marker='' previous='' dirname='' dest='' payload='' staged=''
  local tmp='' marker_tmp='' entry publish=1 candidates=()

  _wezterm_windows_adoptable "$root" || return 1
  if _wezterm_windows_current "$root" "$expected" "$digest"; then
    # Already converged; only the shortcut may need repair.
    _wezterm_windows_shortcut "$root" ||
      shdeps_warn "  warning: could not create the WezTerm Start Menu shortcut; launch $root/current/wezterm-gui.exe"
    return 0
  fi
  marker=$(_wezterm_windows_marker "$root") || marker=''
  if [[ -n $marker ]]; then
    previous=${marker##* }
  elif [[ -L $root/current ]]; then
    # Marker lost mid-swap: the junction target is still the rollback.
    previous=$(readlink "$root/current") || previous=''
    previous=${previous##*/}
    [[ $previous =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}(\.repair\.[a-zA-Z0-9]{8})?$ ]] ||
      previous=''
  fi

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/wezterm-windows.XXXXXXXX") || return 1
  trap 'rm -rf -- "$tmp"; [[ -z $staged ]] || rm -rf -- "$staged"; [[ -z $marker_tmp ]] || rm -f -- "$marker_tmp"' EXIT
  mkdir -p "$tmp/extract" "$root" || return 1
  if ! _wezterm_windows_unzip "$archive" "$tmp/extract"; then
    shdeps_warn '  warning: kept the current WezTerm build: the pinned archive did not unpack safely'
    return 1
  fi
  # The portable zip may nest the executables in one top-level folder;
  # publish the directory that actually holds wezterm.exe.
  while IFS= read -r entry; do
    candidates+=("${entry%/*}")
  done < <(find "$tmp/extract" -iname 'wezterm.exe' -type f)
  if [[ ${#candidates[@]} -ne 1 ]]; then
    shdeps_warn '  warning: kept the current WezTerm build: the pinned archive has no single wezterm.exe'
    return 1
  fi
  payload=${candidates[0]}

  dirname=$expected
  dest=$root/$dirname
  if [[ -e $dest ]]; then
    if [[ -d $dest && ! -L $dest ]] &&
      _wezterm_windows_valid_dir "$dest" "$expected" &&
      [[ $(cat "$dest/.dotfiles-wezterm-version" 2>/dev/null) == "$expected $digest" ]]; then
      publish=0 # A complete earlier deployment of this pin; reuse it.
    elif [[ $previous == "$dirname" ]]; then
      # The active directory is damaged; publish a repair generation so
      # the junction switches in one operation and never sees a partial
      # tree, mirroring the macOS bundle repair.
      dirname=$(printf '%s.repair.%08x' "$expected" "$(($(date +%s) ^ $$))")
      [[ ! -e $root/$dirname ]] || return 1
    else
      mv -- "$dest" "$dest.invalid.$(date +%Y%m%d%H%M%S)" || return 1
    fi
  fi
  if ((publish)); then
    # Stage on the target volume and validate there: a Windows binary
    # launched from a Linux path goes through a UNC translation that a
    # portable build may not survive, and the tree that gets published
    # is the tree that was checked. Nothing here has touched the
    # active build yet.
    staged=$(mktemp -d "$root/.stage.XXXXXXXX") || return 1
    cp -a "$payload/." "$staged/" || return 1
    if ! _wezterm_windows_valid_dir "$staged" "$expected"; then
      shdeps_warn '  warning: kept the current WezTerm build: the new one is damaged or not allowed to run on this host'
      return 1
    fi
    printf '%s %s\n' "$expected" "$digest" >"$staged/.dotfiles-wezterm-version" || return 1
    # Same-volume rename publishes the complete tree.
    mv -- "$staged" "$root/$dirname" || return 1
    staged=''
  fi

  if ! _wezterm_windows_junction "$root" "$dirname"; then
    # Restore the previous pointer so a failed swap leaves the last
    # known-good build launchable.
    if [[ -n $previous && -d $root/$previous ]]; then
      _wezterm_windows_junction "$root" "$previous" || true
    fi
    shdeps_warn "  warning: could not point $root/current at build $expected"
    return 1
  fi
  # The marker publishes last, atomically: until it names the new build,
  # exists() keeps reporting not-converged and the next run retries.
  marker_tmp=$(mktemp "$root/.current.version.XXXXXXXX") || return 1
  printf '%s %s %s\n' "$expected" "$digest" "$dirname" >"$marker_tmp" || return 1
  mv -f -- "$marker_tmp" "$root/current.version" || return 1
  marker_tmp=''

  _wezterm_windows_shortcut "$root" ||
    shdeps_warn "  warning: could not create the WezTerm Start Menu shortcut; launch $root/current/wezterm-gui.exe"
  _wezterm_windows_prune "$root" "$dirname" "$previous"
  # Staging directories from a killed run; the active swap is done, so
  # anything left is stale.
  for entry in "$root"/.stage.*; do
    [[ -d $entry && ! -L $entry ]] || continue
    rm -rf -- "$entry" 2>/dev/null || true
  done
)

_wezterm_linux() {
  local manager=$1 target=$2 expected=$3 archive package dnf_action=install
  shift 3
  case "$manager" in
    apt) sudo apt-get install -y --allow-downgrades --reinstall "$@" ;;
    dnf)
      # Install skips an already-registered build even if its CLI is missing.
      _wezterm_rpm_current "$target" "$expected" && dnf_action=reinstall
      sudo dnf "$dnf_action" -y "$@"
      ;;
    pacman)
      # Pacman reads the detached signature beside the named package.
      archive=$(_wezterm_arch_archive) || return 1
      for package in "$@"; do
        [[ ${package##*/} == "$archive" ]] || continue
        sudo pacman -U --noconfirm "$package"
        return
      done
      return 1
      ;;
    *) return 1 ;;
  esac
}

install() {
  local os manager='' target expected='' urls=() digests=() root=''
  os=$(shdeps_platform) || return 1
  _wezterm_skip "$os" && return 0
  if [[ $os == wsl ]]; then
    root=$(_wezterm_windows_root) || {
      (($? == 2)) && return 0
      shdeps_warn '  warning: could not resolve the Windows WezTerm deployment root'
      return 1
    }
  fi
  target=$(_wezterm_target "$os") || return 1
  [[ $os == linux ]] && { manager=$(shdeps_pkg_mgr) || return 1; }
  if ! _wezterm_pin "$target" || ! _wezterm_packages "$os" "$manager" "$target"; then
    shdeps_warn "  warning: no valid WezTerm build pin for $target"
    return 1
  fi
  if [[ $manager == pacman ]]; then
    # The Arch OpenSSL 4 rebuild declares an unversioned dependency. On a
    # partially updated host pacman could replace a working app with one
    # linked to libraries the host doesn't have yet.
    if ! pacman -T 'openssl>=4' >/dev/null; then
      shdeps_warn '  warning: update Arch before installing the pinned WezTerm build (OpenSSL 4 required)'
      return 1
    fi
    if pacman -Q wezterm-shell-integration >/dev/null 2>&1; then
      shdeps_warn '  warning: update Arch to retire the old wezterm-shell-integration package before applying the WezTerm pin'
      return 1
    fi
  fi
  if [[ $os == wsl ]]; then
    _wezterm_windows_adoptable "$root" || return 1
    command -v python3 >/dev/null 2>&1 || {
      shdeps_warn '  warning: python3 is required to unpack the Windows WezTerm build'
      return 1
    }
  fi
  if [[ $os == wsl ]] &&
    _wezterm_windows_current "$root" "$expected" "${digests[0]}"; then
    # Already current: no download, only shortcut repair.
    _wezterm_windows_shortcut "$root" ||
      shdeps_warn "  warning: could not create the WezTerm Start Menu shortcut; launch $root/current/wezterm-gui.exe"
    return 0
  fi
  # Shdeps may restart the hook after prompting for sudo. Do that before
  # starting the staging subshell so the request exits the whole hook.
  if [[ $os == linux ]]; then
    shdeps_require_sudo || return 1
  fi

  _wezterm_stage "$os" "$manager" "$target" "$expected" "$root"
}

_wezterm_stage() (
  local os=$1 manager=$2 target=$3 expected=$4 root=${5:-} packages=() tmp index url
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/wezterm.XXXXXXXX") || return 1
  trap 'rm -rf -- "$tmp"' EXIT
  for index in "${!urls[@]}"; do
    url=${urls[index]}
    packages+=("$tmp/${url##*/}")
    _wezterm_fetch "$url" "${digests[index]}" "${packages[index]}" ||
      return 1
  done
  if [[ $os == macos ]]; then
    [[ ${#packages[@]} -eq 1 ]] || return 1
    _wezterm_macos "${packages[0]}" "$expected" "${digests[0]}" || return 1
  elif [[ $os == wsl ]]; then
    [[ ${#packages[@]} -eq 1 ]] || return 1
    _wezterm_windows "${packages[0]}" "$expected" "${digests[0]}" "$root" || return 1
  else
    _wezterm_linux "$manager" "$target" "$expected" "${packages[@]}" || return 1
  fi
  if ! exists; then
    shdeps_warn "  warning: WezTerm did not converge to build $expected"
    return 1
  fi
  rm -rf -- "$(_wezterm_downloads)"
)
