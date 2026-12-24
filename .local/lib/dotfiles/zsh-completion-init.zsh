# zsh-completion-init.zsh — start zsh completion with every completion folder.
#
# `compinit` maps commands to completion functions once per shell, from the
# folders that are on `fpath` at that moment, and keeps the result in a dump
# file. Two things made completions go missing without a message: a system rc
# file that runs `compinit` before our folders are on `fpath`, and a dump that
# is trusted although completion files came or went since it was written.
#
# So whoever starts completion calls `_zsh_completion_init`: the interactive
# layer, or an overlay whose system rc runs `compinit` earlier.

# Put our completion folders on `fpath`, each once.
_zsh_completion_fpath() {
  emulate -L zsh
  local dir

  # Prepended one by one, so the last folder is searched first.
  for dir in \
    "$HOME/.local/share/zsh-users/zsh-completions/src" \
    "$HOME/.local/share/zsh/site-functions" \
    "$HOME/.grok/completions/zsh"; do
    [[ -d "$dir" ]] || continue
    ((${fpath[(Ie)$dir]})) || fpath=("$dir" "$fpath[@]")
  done
}

# Set REPLY to one line that names every completion file on `fpath`. Listing
# about 1300 names takes 2 ms. Modification times would cost less but change
# on every `dot update`, which links the same files again.
_zsh_completion_signature() {
  emulate -L zsh
  setopt extendedglob
  # The glob's order must not depend on the locale of the calling shell.
  local LC_ALL=C
  local dir
  local -a names

  REPLY="# completion files: zsh $ZSH_VERSION"
  for dir in "$fpath[@]"; do
    # The same pattern that `compinit` scans, without links whose file is gone:
    # they are skipped below, and must count as new once the file is back.
    names=("$dir"/^([^_]*|*~|*.zwc)(N-^@:t))
    REPLY+=" ${(q)dir}: ${(j: :)${(q)names[@]}}"
  done
}

# Set REPLY to the dump file for this `fpath` and user. Login and other shells
# can have different folders; with one shared file they would rebuild it in
# turns. A root shell that keeps our HOME trusts other files than we do. The
# file is directly in the shell cache folder, so `reloadsh` clears it.
_zsh_completion_dump_file() {
  emulate -L zsh
  local text="$ZSH_VERSION $EUID ${(j.:.)fpath}" char
  integer key=5381

  ((${+functions[_tool_cache_dir]})) && _tool_cache_dir || return 1
  for char in "${(@s..)text}"; do
    # `let`, because the formatter cannot read a character code in `((`.
    let "key = (key * 33 + #char) % 4294967296"
  done
  REPLY="$REPLY/zcompdump-$key"
}

# Move the dump in BUILD_DIR to DUMP with its SIGNATURE and a compiled copy,
# which loads three times faster. Zsh prefers the copy whenever it is not older
# than the dump, so the pair changes under a lock: two shells that rebuild at
# once must not leave the dump of one beside the copy of the other. Every
# failure only means that a later shell rebuilds or loads the plain dump.
_zsh_completion_publish() {
  emulate -L zsh
  local build_dir="$1" dump="$2" signature="$3"
  # A compiled file works only under the name it was compiled from.
  local build="$build_dir/${dump:t}"
  (
    trap 'command rm -rf -- "$build_dir"' EXIT HUP INT TERM
    [[ -s "$build" ]] || exit
    print -r -- "$signature" >>|"$build" || exit
    zcompile -U "$build.zwc" "$build"

    local lock_file="${dump:h}/.zcompdump.lock" lock_fd
    : >>|"$lock_file" && zmodload -F zsh/system b:zsystem || exit
    zsystem flock -f lock_fd -t 0 "$lock_file" || exit

    command rm -f -- "$dump.zwc" && command mv -f -- "$build" "$dump" || exit
    [[ ! -s "$build.zwc" ]] || command mv -f -- "$build.zwc" "$dump.zwc"

    # Dumps for an `fpath` that no shell has any more, and killed builds.
    local -a old=("${dump:h}"/zcompdump-*(N.mh+168) "${dump:h}"/zcompdump-*.build.*(N/mh+24))
    ((${#old} == 0)) || command rm -rf -- "$old[@]"
  ) 2>/dev/null
  return 0
}

# Load completion, rebuilding the dump unless it lists exactly the completion
# files of today.
_zsh_completion_init() {
  emulate -L zsh
  local REPLY dump="" signature content build_dir=""
  local -a insecure dangling recent

  _zsh_completion_fpath
  autoload -Uz compinit compaudit
  if _zsh_completion_dump_file; then
    dump="$REPLY"
    _zsh_completion_signature
    signature="$REPLY"

    # A changed `#compdef` line keeps its file name, so also rebuild daily.
    local -a fresh=("$dump"(N.mh-24))
    if ((${#fresh})); then
      content="$(<"$dump")"
      if [[ "${content[-${#signature},-1]}" == "$signature" ]]; then
        compinit -C -d "$dump"
        return
      fi
    fi
    build_dir="$(command mkdir -p -- "${dump:h}" 2>/dev/null &&
      command mktemp -d "$dump.build.XXXXXX" 2>/dev/null)"
  fi

  # `-i` skips what other users could change. The question that `compinit` asks
  # otherwise would stop every shell without a terminal. Before zsh 5.9 it
  # leaves the skipped folders on `fpath`, where a function can still load.
  insecure=("${(@f)$(compaudit 2>/dev/null)}")
  insecure=("${(@)insecure:#}")
  if ((${#insecure})); then
    print -u2 "zsh: skipped completions that other users can change; run compaudit for the list"
    fpath=("${(@)fpath:|insecure}")
  fi

  # A removed tool can leave a link to its completion file behind. `compinit`
  # would print an error for it, and ignore a working file of the same name in
  # a later folder. It has no option for this, but it skips what its audit puts
  # in `_i_wfiles`. The audit is done, so replace the one it runs.
  dangling=(${^fpath}/_*(N-@))
  if ((${#dangling})); then
    compaudit() { _i_wfiles=("$insecure[@]" "$dangling[@]"); }
  fi

  {
    # `-D` starts completion without writing a dump, for want of a place.
    if [[ -z "$build_dir" ]]; then
      compinit -i -D
      return
    fi
    compinit -i -d "$build_dir/${dump:t}"
  } always {
    # `compinit` brings the real audit back only when it finishes. Ctrl-C must
    # not leave a shell whose audit accepts everything.
    if ((${#dangling})); then
      unfunction compaudit
      autoload -Uz compaudit
    fi
  }
  typeset -g _comp_dumpfile="$dump"

  # The signature promises that every listed file was read. Keep no dump while
  # some were skipped, or may still have been half written; the next shell
  # tries again. `^ms-0@` leaves out dates in the future, which never age, and
  # the links that were skipped above.
  recent=(${^fpath}/_*(N-ms-60^ms-0@))
  if ((${#insecure} == 0 && ${#recent} == 0)); then
    _zsh_completion_publish "$build_dir" "$dump" "$signature"
  else
    command rm -rf -- "$build_dir"
  fi
  return 0
}

# Start completion again after a system rc file ran `compinit` without this
# helper. Forget what it found first: `compinit` keeps entries that exist, so
# they would win over ours and end up in our dump. Commands that only the
# system rc knows, such as from its own `compdef` calls, are kept.
_zsh_completion_restart() {
  emulate -L zsh
  local name
  local -A comps=("${(@kv)_comps}") services=("${(@kv)_services}")
  unset _comps _services _patcomps _postpatcomps _compautos
  _zsh_completion_init
  ((${+_comps})) || return 0
  for name in "${(@k)comps}"; do
    ((! ${+_comps[$name]})) || continue
    _comps[$name]="$comps[$name]"
    # What `compdef alias=command` completes as.
    ((! ${+services[$name]})) || _services[$name]="$services[$name]"
  done
}
