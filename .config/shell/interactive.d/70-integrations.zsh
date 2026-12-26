# Interactive tool integrations: shell extensions, completions, functions.

# ── History (before tools — atuin reads HISTFILE at init) ─────────────────

HISTSIZE=130000
SAVEHIST=130000
HISTFILE=~/.zsh_history
setopt APPEND_HISTORY
setopt HIST_IGNORE_DUPS
setopt HIST_IGNORE_SPACE
setopt HIST_FIND_NO_DUPS
setopt HIST_REDUCE_BLANKS
setopt AUTO_CD
# Treat `# ...` as a comment at the prompt, as scripts already do: pasted
# snippets and lines agents type into tmux panes otherwise pass `#` and the
# note as arguments (`rm -rf build # clean` also targets `#` and `clean`).
setopt INTERACTIVE_COMMENTS

# ── Platform ──────────────────────────────────────────────────────────────

if [[ "$_UNAME" == "Darwin" ]]; then
  if [[ -z "${NVIM:-}" ]]; then
    test -e "${HOME}/.iterm2_shell_integration.zsh" && . "${HOME}/.iterm2_shell_integration.zsh"
    . "$HOME/.config/wezterm/shell-integration.sh"
  fi
fi

# ── Tool integrations (after history, before plugins) ─────────────────────

# Completion folders and the completion dump. With the helper loaded, this file
# is being re-sourced or a system rc file has started completion through it:
# do not rescan, and do not put back a folder that was skipped as insecure.
# Newly installed completion files need a fresh shell. A `compinit` that a
# system rc ran without the helper did not know our folders, so start again.
if ((! ${+functions[_zsh_completion_init]})); then
  . "${${(%):-%x}:a:h:h:h:h}/.local/lib/dotfiles/zsh-completion-init.zsh"
  if ((${+_comps})); then
    _zsh_completion_restart
  else
    _zsh_completion_init
  fi
fi

# Completion: navigable menu, case-insensitive matching
zstyle ':completion:*' menu select
zstyle ':completion:*' matcher-list 'm:{a-z}={A-Z}'

_tool_init fzf fzf --zsh
_tool_init ds ds init zsh
_tool_init zoxide zoxide init zsh
# Atuin's setup runs `atuin uuid` in every new shell, which costs about 75 ms on
# macOS. It skips that when both variables are already set for this shell, so
# make the same number here: UUID version 7, a time in ms and 74 random bits.
_atuin_new_session() {
  emulate -L zsh
  # Without this, musl reads a byte above 127 as a character of its own.
  setopt no_multibyte
  local LC_ALL=C bytes char id
  integer index=0 value
  zmodload -F zsh/datetime p:EPOCHREALTIME 2>/dev/null || return
  read -r -u 0 -k 10 bytes </dev/urandom 2>/dev/null && ((${#bytes} == 10)) || return
  printf -v id '%012x' "${${EPOCHREALTIME/./}[1,13]}" || return
  for char in "${(@s..)bytes}"; do
    let "value = #char"
    # The version and the variant take the high bits of bytes 1 and 3.
    ((index == 0)) && ((value = value & 15 | 112))
    ((index == 2)) && ((value = value & 63 | 128))
    printf -v char '%02x' $value
    id+=$char
    ((index += 1))
  done
  ((${#id} == 32)) || return
  export ATUIN_SESSION=$id ATUIN_SHLVL=$SHLVL
}
if ((${+commands[atuin]})) &&
  [[ -z "${ATUIN_SESSION:-}" || "${ATUIN_SHLVL:-}" != "$SHLVL" ]]; then
  _atuin_new_session || :
fi
unfunction _atuin_new_session
_tool_init atuin atuin init zsh --disable-up-arrow
# Atuin saves a command before it runs, and the shell waits for that: about 80 ms
# on macOS. After `exit` nobody needs the wait, so save that one while the shell
# ends. The shell still waits for a small `sh`, which ignores the hangup of the
# closing terminal first and then starts Atuin: from its first moment on, the
# process that saves is safe. zsh cannot do this itself, since before 5.9 it
# passes on no ignored signal. No descriptor of the terminal goes along, which
# would hold it open. All this holds only for the call known here; another
# version of the hook stays as it is.
if ((${+functions[_atuin_preexec]})) &&
  [[ "${functions[_atuin_preexec]}" == *'=$(atuin history start -- "$1")'* ]]; then
  functions[_atuin_preexec_wait]=${functions[_atuin_preexec]}
  _atuin_preexec() {
    # Wait as ever unless the shell is certain to end: it stays when it has jobs,
    # and `logout` needs a login shell. Wait also where the process could not
    # outlive the shell: as the first process of a container, whose end stops
    # all others, or without job control, in the group that the terminal ends.
    if (($$ != 1 && ! ${#jobstates})) && [[ -o monitor ]]; then
      case "$1" in
        exit | exit\ <-> | logout | logout\ <->)
          if [[ "$1" == exit* || -o login ]]; then
            sh -c 'trap "" HUP
              atuin history start -- "$1" </dev/null >/dev/null 2>&1 &' sh "$1"
            return
          fi
          ;;
      esac
    fi
    _atuin_preexec_wait "$@"
  }
fi
_atuin_herdr_widget

# ── Plugins (after tools — ordering within section matters) ───────────────
# autosuggestions → fast-syntax-highlighting (wraps ZLE widgets) →
# history-substring-search (needs syntax-highlighting for colored matches)

_zsh_plugin_dir="$HOME/.local/share/zsh-users"
_fzf_tab_plugin_dir="$HOME/.local/share/Aloxaf/fzf-tab"
_fsh_plugin_dir="$HOME/.local/share/zdharma-continuum/fast-syntax-highlighting"

zstyle ':fzf-tab:complete:*' fzf-flags --height=45% --reverse
zstyle ':fzf-tab:*' switch-group '<' '>'

# All widget-wrapping plugins below load before the first prompt. Bind
# autosuggestions once after that final ordering instead of rescanning and
# rebinding every ZLE widget on every subsequent prompt.
typeset -g ZSH_AUTOSUGGEST_MANUAL_REBIND=1

[[ -f "$_fzf_tab_plugin_dir/fzf-tab.plugin.zsh" ]] &&
  source "$_fzf_tab_plugin_dir/fzf-tab.plugin.zsh"

[[ -f "$_zsh_plugin_dir/zsh-autosuggestions/zsh-autosuggestions.zsh" ]] &&
  source "$_zsh_plugin_dir/zsh-autosuggestions/zsh-autosuggestions.zsh"

[[ -f "$_fsh_plugin_dir/fast-syntax-highlighting.plugin.zsh" ]] &&
  source "$_fsh_plugin_dir/fast-syntax-highlighting.plugin.zsh"

if [[ -f "$_zsh_plugin_dir/zsh-history-substring-search/zsh-history-substring-search.zsh" ]]; then
  source "$_zsh_plugin_dir/zsh-history-substring-search/zsh-history-substring-search.zsh"
  bindkey '^[[A' history-substring-search-up
  bindkey '^[[B' history-substring-search-down
  bindkey -M vicmd 'k' history-substring-search-up
  bindkey -M vicmd 'j' history-substring-search-down
fi

unset _zsh_plugin_dir
unset _fzf_tab_plugin_dir
unset _fsh_plugin_dir

# ── Keybindings (after plugins — avoid clobbering widget bindings) ────────

# Home/End variants emitted by macOS terminals directly, through SSH, and
# through tmux.
for _key in '\e[H' '\eOH' '\e[1~' '\e[7~'; do
  bindkey "$_key" beginning-of-line
  bindkey -M vicmd "$_key" beginning-of-line
done
for _key in '\e[F' '\eOF' '\e[4~' '\e[8~'; do
  bindkey "$_key" end-of-line
  bindkey -M vicmd "$_key" end-of-line
done
unset _key

bindkey '\e[1;5D' backward-word
bindkey '\e[1;5C' forward-word
bindkey -M vicmd '\e[1;5D' backward-word
bindkey -M vicmd '\e[1;5C' forward-word

# Swallow focus-in/out reports. A program that dies without cleaning up (the
# remote tmux of a dropped ssh session) can leave focus reporting on, and the
# line editor would beep at the report every pane or window switch sends.
# __term_restore (59-prompt.sh) turns the mode off; this covers the cases it
# cannot see, such as a remote that exits with an ordinary status.
__term_ignore_report() { :; }
zle -N __term_ignore_report
for _key in '\e[I' '\e[O'; do
  bindkey "$_key" __term_ignore_report
  bindkey -M vicmd "$_key" __term_ignore_report
done
unset _key
