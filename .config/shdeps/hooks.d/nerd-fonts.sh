# shellcheck shell=bash
# Hook for nerd-fonts — patched fonts for terminal/editor icons.

# Only the primary terminal/editor font is guaranteed. FiraCode and MesloLGM
# stay in the WezTerm and VS Code fallback stacks as opportunistic fallbacks
# when the host already provides them, but are not installed here: they add
# ~240 MiB for a few Cyrillic/Greek/IPA glyphs JetBrains Mono lacks, while
# their Nerd Font icon coverage is identical. Dropping an entry also drops it
# from `uninstall`, so already-installed copies must be removed by hand.
_nerd_fonts_entries() {
  printf '%s\n' \
    "JetBrains Mono Nerd Font|font-jetbrains-mono-nerd-font|ttf-jetbrains-mono-nerd|JetBrainsMono|JetBrainsMono"
}

# Any installed desktop session, for a login screen or remote desktop.
_nerd_fonts_sessions() {
  local dir
  for dir in /usr/share /usr/local/share "$HOME/.local/share"; do
    compgen -G "$dir/xsessions/*.desktop" && return 0
    compgen -G "$dir/wayland-sessions/*.desktop" && return 0
  done
  return 1
}

# Succeed only when nothing on this host can show the font. Terminals draw text
# with the fonts of the machine they run on, so a server reached over SSH needs
# none, whatever its editor, prompt or tmux print. DISPLAY is no evidence: cron
# and SSH runs of a desktop have none. Every doubt keeps the font.
_nerd_fonts_unneeded() {
  local command
  # Not WSL either: its terminal is a Windows program, set up from here.
  [[ $(shdeps_platform) == linux ]] || return 1
  _nerd_fonts_sessions >/dev/null && return 1
  # The PATH of a scheduled run can lack the directory of xrdp.
  [[ ! -e /etc/systemd/system/display-manager.service && ! -e /usr/sbin/xrdp ]] || return 1
  for command in Xorg Xwayland startx xrdp Xvnc Xtigervnc weston sway Hyprland niri labwc river \
    kwin_wayland gnome-shell cosmic-comp; do
    command -v "$command" >/dev/null 2>&1 && return 1
  done
  case "$(systemctl get-default 2>/dev/null)" in
    multi-user.target) return 0 ;;
    graphical.target)
      # Some server images boot to this target without a desktop. An installed
      # terminal app says that someone uses one here all the same.
      for command in wezterm-gui kitty alacritty ghostty foot konsole gnome-terminal \
        xfce4-terminal ptyxis kgx xterm; do
        command -v "$command" >/dev/null 2>&1 && return 1
      done
      return 0
      ;;
  esac
  return 1
}

# Whether directory $1 holds what install() downloads and nothing else.
_nerd_font_downloaded() {
  local dir=$1 family=$2 file found=1
  [[ -d $dir && ! -L $dir ]] || return 1
  while IFS= read -r file; do
    [[ $file == "$dir/$family"*NerdFont*.ttf ]] || return 1
    found=0
  done < <(find "$dir" -mindepth 1)
  return "$found"
}

# Print the download directories that a host without a desktop can drop.
_nerd_fonts_leftover() {
  local entry _name _brew _pacman _zip font_dir
  while IFS= read -r entry; do
    IFS='|' read -r _name _brew _pacman _zip font_dir <<<"$entry"
    if _nerd_font_downloaded "$HOME/.local/share/fonts/$font_dir" "$font_dir"; then
      printf '%s\n' "$HOME/.local/share/fonts/$font_dir"
    fi
  done < <(_nerd_fonts_entries)
}

_nerd_font_installed() {
  local brew_pkg="$1" pacman_pkg="$2" font_dir="$3"
  case "$(shdeps_pkg_mgr)" in
    brew)
      # Check caskroom directory directly — avoids ~1.4s Ruby overhead per
      # brew list call. Fonts are casks so they live in Caskroom, not Cellar.
      if [[ -z "${_NERD_CASKROOM:-}" ]]; then
        _NERD_CASKROOM="$(brew --caskroom 2>/dev/null)"
      fi
      if [[ "$brew_pkg" != "-" && -n "$_NERD_CASKROOM" && -d "$_NERD_CASKROOM/$brew_pkg" ]]; then
        return 0
      fi
      ;;
    pacman)
      if [[ "$pacman_pkg" != "-" ]] && pacman -Q "$pacman_pkg" &>/dev/null; then
        return 0
      fi
      ;;
  esac
  [[ -n "$font_dir" ]] && ls "$HOME/.local/share/fonts/$font_dir"/*.ttf &>/dev/null 2>&1
}

_nerd_font_version() {
  local brew_pkg="$1" pacman_pkg="$2"
  if [[ "$brew_pkg" != "-" ]] && command -v brew &>/dev/null; then
    if [[ -z "${_NERD_CASKROOM:-}" ]]; then
      _NERD_CASKROOM="$(brew --caskroom 2>/dev/null)"
    fi
    if [[ -n "$_NERD_CASKROOM" && -d "$_NERD_CASKROOM/$brew_pkg" ]]; then
      basename -a "$_NERD_CASKROOM/$brew_pkg"/* 2>/dev/null | sort -V | tail -n 1
      return
    fi
  fi
  if [[ "$pacman_pkg" != "-" ]] && command -v pacman &>/dev/null; then
    pacman -Q "$pacman_pkg" 2>/dev/null | awk '{print $2}'
  fi
}

exists() {
  if _nerd_fonts_unneeded; then
    # Report a leftover copy as missing, so that install() removes it.
    [[ -z $(_nerd_fonts_leftover) ]]
    return
  fi
  local entry name brew_pkg pacman_pkg _nerd_zip font_dir
  while IFS= read -r entry; do
    IFS='|' read -r name brew_pkg pacman_pkg _nerd_zip font_dir <<<"$entry"
    if ! _nerd_font_installed "$brew_pkg" "$pacman_pkg" "$font_dir"; then
      return 1
    fi
  done < <(_nerd_fonts_entries)
  return 0
}

version() {
  if _nerd_fonts_unneeded; then
    printf 'not needed without a desktop\n'
    return
  fi
  local installed=0 total=0 entry name brew_pkg pacman_pkg _nerd_zip font_dir version versions=()
  while IFS= read -r entry; do
    IFS='|' read -r name brew_pkg pacman_pkg _nerd_zip font_dir <<<"$entry"
    total=$((total + 1))
    if _nerd_font_installed "$brew_pkg" "$pacman_pkg" "$font_dir"; then
      installed=$((installed + 1))
      version="$(_nerd_font_version "$brew_pkg" "$pacman_pkg")"
      [[ -n "$version" ]] && versions+=("$version")
    fi
  done < <(_nerd_fonts_entries)
  if [[ "${#versions[@]}" -gt 0 ]]; then
    printf '%s\n' "${versions[@]}" | sort -Vu | paste -sd ',' - | awk -v installed="$installed" -v total="$total" '
      {
        if (index($0, ",") == 0 && installed == total) {
          print $0
        } else {
          printf "%s/%s font families installed -- %s\n", installed, total, $0
        }
      }'
  else
    printf '%s/%s font families installed\n' "$installed" "$total"
  fi
}

install() {
  if _nerd_fonts_unneeded; then
    local leftover
    while IFS= read -r leftover; do
      [[ -n $leftover ]] || continue
      rm -rf -- "$leftover" || return 1
      if command -v fc-cache &>/dev/null; then fc-cache -f 2>/dev/null || true; fi
    done <<<"$(_nerd_fonts_leftover)"
    return 0
  fi
  local entry name brew_pkg pacman_pkg nerd_zip font_dir
  while IFS= read -r entry; do
    IFS='|' read -r name brew_pkg pacman_pkg nerd_zip font_dir <<<"$entry"

    # Skip already-installed fonts unless reinstalling
    if ! shdeps_reinstall && _nerd_font_installed "$brew_pkg" "$pacman_pkg" "$font_dir"; then continue; fi

    # Install via native package manager where available
    case "$(shdeps_pkg_mgr)" in
      brew)
        if [[ "$brew_pkg" != "-" ]]; then
          if shdeps_reinstall && brew list "$brew_pkg" &>/dev/null; then
            brew upgrade "$brew_pkg" &>/dev/null && continue
          else
            brew install "$brew_pkg" &>/dev/null && continue
          fi
        fi
        ;;
      pacman)
        if [[ "$pacman_pkg" != "-" ]]; then
          local pacman_flags=(--noconfirm)
          shdeps_reinstall || pacman_flags+=(--needed)
          sudo pacman -S "${pacman_flags[@]}" "$pacman_pkg" &>/dev/null && continue
        fi
        ;;
    esac

    # The asset name is stable, so GitHub can resolve the latest release
    # as part of the download without a separate REST request.
    if [[ "$nerd_zip" == "-" ]]; then
      shdeps_warn "  warning: no install method for $name on $(shdeps_pkg_mgr)"
      continue
    fi
    if ! command -v unzip >/dev/null 2>&1; then
      shdeps_warn "  warning: unzip is needed to install $name"
      continue
    fi
    local url tmp
    url="https://github.com/ryanoasis/nerd-fonts/releases/latest/download/$nerd_zip.zip"
    tmp=$(mktemp -d) || continue
    local dest="$HOME/.local/share/fonts/$font_dir"
    if shdeps_curl -fsSL --no-netrc -H 'Authorization:' "$url" -o "$tmp/font.zip" 2>/dev/null; then
      mkdir -p "$dest"
      unzip -qo "$tmp/font.zip" '*.ttf' -d "$dest" 2>/dev/null ||
        shdeps_warn "  warning: failed to unpack $name"
      if command -v fc-cache &>/dev/null; then fc-cache -f "$dest" 2>/dev/null || true; fi
    else
      shdeps_warn "  warning: failed to download $name"
    fi
    rm -rf "$tmp"
  done < <(_nerd_fonts_entries)
  # A download or an archive that failed must not count as installed, or every
  # update tries again and reports a change.
  exists
}

uninstall() {
  local entry name brew_pkg pacman_pkg _nerd_zip font_dir
  while IFS= read -r entry; do
    IFS='|' read -r name brew_pkg pacman_pkg _nerd_zip font_dir <<<"$entry"
    case "$(shdeps_pkg_mgr)" in
      brew)
        if [[ "$brew_pkg" != "-" ]] && brew list "$brew_pkg" &>/dev/null; then
          shdeps_warn "  $name: remove manually via: brew uninstall $brew_pkg"
          continue
        fi
        ;;
      pacman)
        if [[ "$pacman_pkg" != "-" ]] && pacman -Q "$pacman_pkg" &>/dev/null; then
          shdeps_warn "  $name: remove manually via: sudo pacman -R $pacman_pkg"
          continue
        fi
        ;;
    esac
    # GitHub-installed fonts: remove the font directory, unless the user keeps fonts
    # of their own in it.
    if _nerd_font_downloaded "$HOME/.local/share/fonts/$font_dir" "$font_dir"; then
      rm -rf "$HOME/.local/share/fonts/$font_dir"
    elif [[ -n "$font_dir" && -d "$HOME/.local/share/fonts/$font_dir" ]] &&
      ! rmdir "$HOME/.local/share/fonts/$font_dir" 2>/dev/null; then
      shdeps_warn "  $name: other files are in ~/.local/share/fonts/$font_dir; remove it manually"
    fi
  done < <(_nerd_fonts_entries)
  if command -v fc-cache &>/dev/null; then fc-cache -f 2>/dev/null || true; fi
}
