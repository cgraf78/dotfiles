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
# After `exit`, do not wait for Atuin to save that line.
. "${${(%):-%x}:a:h:h:h:h}/.local/lib/dotfiles/zsh-atuin-exit.zsh"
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

# Delete and Ctrl-Delete, as readline has them by default.
bindkey '\e[3~' delete-char
bindkey '\e[3;5~' kill-word
bindkey -M vicmd '\e[3~' delete-char
bindkey -M vicmd '\e[3;5~' kill-word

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

# Ignore keys that have no binding, such as Shift-Enter, Page Up, or F5. They
# start with Esc, which leaves vi insert mode, and the rest then ran as vi
# commands: Shift-Enter emptied the line. zsh runs the longest binding that
# matches, so keys with one of their own never get here.
# The rest may take as long to arrive as zsh waits for a longer binding (0.4 s).
__term_ignore_key() {
  local _char
  read -rsk 1 -t 0.4 _char || return 0
  # The Linux console sends F1 to F5 as Esc [ [ and a letter.
  [[ $_char == '[' ]] && _char=
  while [[ $_char != [@-~] ]] && read -rsk 1 -t 0.4 _char; do :; done
}
zle -N __term_ignore_key
bindkey '\e[' __term_ignore_key
# visual and viopp have keys of their own below Esc [, so zsh does not look
# this one up in vicmd for them.
for _keymap in vicmd visual viopp; do
  bindkey -M "$_keymap" '\e[' __term_ignore_key
done
unset _keymap
# F1 to F4. Not all of Esc O: typed by hand, that opens a line in vi mode. Only
# a P, Q, R or S typed quickly behind it is lost.
for _key in '\eOP' '\eOQ' '\eOR' '\eOS'; do
  bindkey "$_key" __term_ignore_report
  bindkey -M vicmd "$_key" __term_ignore_report
done
unset _key
