# shellcheck shell=bash
# Homebrew environment. Final PATH priority is normalized by 90-path.sh.

# Load what `brew shellenv` prints. The command costs 30 to 60 ms in every new
# shell, so zsh keeps its text, which expands PATH, MANPATH and INFOPATH only
# when it runs. The first line of the cache names the shell, the system and the
# exact state of Homebrew's own files; when any of it differs, brew runs again.
# Bash has no way to see that state without starting a program, so it asks brew
# every time. reloadsh clears the cache folder.
_dot_brew_shellenv() {
  local prefix=/opt/homebrew cache state text tmp input now
  if [ -z "${ZSH_VERSION:-}" ]; then
    eval "$("$prefix/bin/brew" shellenv bash)"
    return
  fi
  # With its folders already in front, `brew shellenv` prints nothing.
  case "$PATH:" in "$prefix/bin:$prefix/sbin:"*) return 0 ;; esac
  case "${XDG_CACHE_HOME:-}" in
    /*) cache="$XDG_CACHE_HOME/shell/brew-shellenv.zsh" ;;
    *) cache="${HOME:-/nonexistent}/.cache/shell/brew-shellenv.zsh" ;;
  esac
  state="# zsh $ZSH_VERSION ${OSTYPE:-}"
  local -A file
  zmodload -F zsh/stat b:zstat 2>/dev/null &&
    zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null || state=
  now=${EPOCHSECONDS:-0}
  for input in "$prefix/bin/brew" "$prefix/Library/Homebrew/brew.sh" \
    "$prefix/Library/Homebrew/cmd/shellenv.sh"; do
    # An unknown layout of Homebrew cannot prove that the cache is current.
    # Nor can a file changed in this very second: times are whole seconds, so
    # a second change in it would look the same.
    if [ -z "$state" ] || ! zstat -H file "$input" 2>/dev/null ||
      [ "${file[ctime]}" -ge "$now" ]; then
      state=
      break
    fi
    state="$state $input ${file[size]} ${file[mtime]} ${file[ctime]} ${file[inode]}"
  done
  if [ -n "$state" ] && [ -O "$cache" ] && [ -r "$cache" ]; then
    text=$(<"$cache")
    if [ "${text%%$'\n'*}" = "$state" ]; then
      eval "$text"
      return
    fi
  fi

  text=$("$prefix/bin/brew" shellenv zsh) || return
  [ -n "$text" ] || return 0
  eval "$text"
  # A shell that cannot write the cache still has its environment.
  [ -n "$state" ] || return 0
  (umask 077 && mkdir -p "${cache%/*}") 2>/dev/null || return 0
  tmp=$(mktemp "$cache.tmp.XXXXXX" 2>/dev/null) || return 0
  if { printf '%s\n' "$state" "$text" >|"$tmp"; } 2>/dev/null; then
    mv -f "$tmp" "$cache" 2>/dev/null && return
  fi
  rm -f "$tmp"
}

if [[ "$_UNAME" == "Darwin" ]] && test -x /opt/homebrew/bin/brew; then
  if command -v _shell_env_inherited >/dev/null 2>&1 &&
    _shell_env_inherited HOMEBREW_PREFIX; then
    # Fill-only child of a shell that already ran `brew shellenv`: its exports
    # and PATH are inherited, and re-running it would fork brew, overwrite
    # caller values, and prepend another INFOPATH copy per nesting level.
    # Only zsh's fpath is shell-local, so restore brew's completion dir.
    if [ -n "${ZSH_VERSION:-}" ] &&
      [ -d "$HOMEBREW_PREFIX/share/zsh/site-functions" ]; then
      eval '(( ${fpath[(Ie)$HOMEBREW_PREFIX/share/zsh/site-functions]} )) ||
        fpath=("$HOMEBREW_PREFIX/share/zsh/site-functions" $fpath)'
    fi
  else
    _dot_brew_shellenv || :
  fi
fi
unset -f _dot_brew_shellenv
