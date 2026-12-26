# Zsh prompt: async git info, command timing, PROMPT with exit code.
# __git_prompt and color constants are defined in 59-prompt.sh (shared).

# ---------------------------------------------------------------------------
# Async git prompt: computes git info in background, updates prompt via
# zle reset-prompt when ready.  Shows stale result instantly, refreshes
# ~60ms later (imperceptible).
# ---------------------------------------------------------------------------

# $sysparams[pid] lets the worker subshell report its own pid; zsh keeps
# process substitutions out of $! and the job table, so there is no
# parent-side handle to kill on cancel.
zmodload zsh/system 2>/dev/null
# $EPOCHSECONDS times commands. Without it every prompt prints a math error.
zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null

__git_prompt_result=""
__git_prompt_fd=""
__git_prompt_pwd=""
__git_prompt_token=""
__git_prompt_pidfile="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/dot-git-prompt-async.$$.pid"

# Remove the pidfile without starting a program. zsh runs its exit hook inside
# the signal handler when a closed window or connection ends it. On macOS, a
# child started there while the shell was printing waits forever for the lock
# on the output, and the shell waits for the child. The builtin is also faster,
# and this runs at every prompt.
if zmodload -F zsh/files b:zf_rm 2>/dev/null; then
  __git_prompt_pidfile_cleanup() { zf_rm -f "$__git_prompt_pidfile" 2>/dev/null; }
else
  __git_prompt_pidfile_cleanup() { rm -f "$__git_prompt_pidfile" 2>/dev/null; }
fi

# Cancel any pending async git prompt computation, killing the orphaned
# worker subshell. The worker self-reports pid:token to a $$-scoped pidfile;
# the token must match the current cycle or the entry is stale (a recycled
# pid from a dead shell) and is never killed. Every failure here degrades to
# the old close-the-fd behavior: the orphan exits after its current git call.
__git_prompt_async_cancel() {
  if [[ -n "$__git_prompt_fd" ]]; then
    zle -F "$__git_prompt_fd" 2>/dev/null
    { exec {__git_prompt_fd}<&-; } 2>/dev/null
    __git_prompt_fd=""
  fi
  if [[ -n "$__git_prompt_token" && -r "$__git_prompt_pidfile" ]]; then
    local _reported="" _tok=""
    IFS=: read -r _reported _tok <"$__git_prompt_pidfile" 2>/dev/null
    if [[ "$_tok" == "$__git_prompt_token" ]]; then
      # Never kill 0/empty/non-numeric: `kill 0` signals the whole process
      # group.
      case "$_reported" in
        '' | *[!0-9]* | 0*) ;;
        *) kill "$_reported" 2>/dev/null ;;
      esac
    fi
    __git_prompt_pidfile_cleanup
  fi
  __git_prompt_token=""
}

# Start async git prompt computation.  Called from precmd.
__git_prompt_async_start() {
  __git_prompt_async_cancel
  if [[ "${__git_prompt_pwd}" != "$PWD" ]]; then
    __git_prompt_result=""
    __git_prompt_pwd="$PWD"
  fi
  __git_prompt_token=$RANDOM
  local _tok=$__git_prompt_token _pf=$__git_prompt_pidfile
  exec {__git_prompt_fd}< <(
    print -r -- "$sysparams[pid]:$_tok" >"$_pf" 2>/dev/null
    __git_prompt
  )
  zle -F "$__git_prompt_fd" __git_prompt_async_callback
}

# Callback when background git prompt result is ready.
__git_prompt_async_callback() {
  local fd=$1
  zle -F "$fd"
  IFS= read -r -d '' -u "$fd" __git_prompt_result 2>/dev/null
  exec {fd}<&-
  __git_prompt_fd=""
  # The worker exited; its pidfile entry is stale. Drop the token so a later
  # cancel cannot match it against a recycled pid.
  __git_prompt_token=""
  __git_prompt_pidfile_cleanup
  zle && zle reset-prompt
}

# Command timing via zsh preexec/precmd hooks.
__cmd_time=""
# __cmd_line records that a command ran, so __term_restore and __cmd_notify
# (59-prompt.sh) see each command once; an empty Enter runs no preexec, so
# idle time at the prompt never notifies. zsh hands every precmd hook the
# command's exit status, whatever hooks ran before.
__prompt_preexec() {
  __cmd_start=$EPOCHSECONDS
  __cmd_line=$1
}
__prompt_precmd() {
  local rc=$? elapsed=$((EPOCHSECONDS - ${__cmd_start:-$EPOCHSECONDS}))
  __cmd_start=$EPOCHSECONDS
  if ((elapsed >= 2)); then
    # Dim, inside %{...%} so ZLE counts only the text.
    __cmd_time=$'%{\033[2m%} '"${elapsed}s"$'%{\033[0m%}'
  else
    __cmd_time=""
  fi
  if [[ -n ${__cmd_line:-} ]]; then
    __term_restore "$rc"
    __cmd_notify "$elapsed" "$rc"
    __cmd_line=""
  fi
}
# Inside a multiplexer, the terminal title labels the pane: tmux shows it in
# pane borders and window names. Publish each command line as it starts, so a
# transport such as `ssh metro` is labelled at once and a title left by an
# earlier program never outlives it. Apps that set their own title (Neovim, a
# nested tmux, agents) replace it, and the prompt resets it afterwards.
__title_preexec() {
  case $TERM in
    tmux* | screen*) ;;
    *) return 0 ;;
  esac
  local cmd=${1//[[:cntrl:]]/}
  print -rn -- $'\e]2;'"${cmd[1,60]}"$'\a'
}
autoload -Uz add-zsh-hook
add-zsh-hook preexec __prompt_preexec
add-zsh-hook preexec __title_preexec
add-zsh-hook preexec __prompt_mark_preexec
add-zsh-hook precmd __prompt_precmd
add-zsh-hook precmd __git_prompt_async_start
# Backstop: normal cycles unlink the pidfile in cancel/callback, but a shell
# that exits mid-flight would otherwise litter one tiny file per session.
add-zsh-hook zshexit __git_prompt_pidfile_cleanup

# Set PROMPT with exit status, user@host:path, git info, timing, and a second line.
# Line 1: dim user@host, bold-cyan path, colored git info, dim timing.
# Line 2: exit-colored % (green on success, red on failure).
# Args: $1 - hostname to display (default: %m, the system hostname).
set_prompt() {
  local host="${1:-%m}"
  setopt PROMPT_SUBST
  # dim/nodim: raw ANSI wrapped in %{...%} so ZLE treats them as zero-width.
  # $'...' expands \033 to an actual ESC character at assignment time.
  local dim=$'%{\033[2m%}' nodim=$'%{\033[0m%}'
  # %(?.true.false) — zsh ternary on last exit status.
  # Exit code: bold red [N] only on failure; nothing on success.
  # Line 2 colors %# (% for users, # for root) green/red to match.
  PROMPT="%(?.%b%f.%B%F{red}[%?]%f%b )${dim}%n@${host}${nodim}:%B%F{cyan}%~%f%b"'${__git_prompt_result}${__cmd_time}'$'\n''%(?.%B%F{green}.%B%F{red})%#%f%b '
  # Set the terminal title at every prompt. Under tmux or screen this also
  # clears whatever title the last command's program left on the pane.
  case "$TERM" in
    xterm* | rxvt* | tmux* | screen*)
      PROMPT=$'%{\e]0;%n@'"${host}"$': %~\a%}'"$PROMPT"
      ;;
  esac
  # Wrap marks so ZLE counts them as zero-width. Herdr and Core need the input
  # boundary and continuation marks to distinguish PS2 from input.
  if __prompt_marks_owner tmux; then
    PROMPT=$'%{\e]133;A\a%}'"$PROMPT"
  elif __prompt_marks_owner herdr || __prompt_marks_owner ghostty; then
    local input=$'%{\e]133;B\a%}' continuation=$'%{\e]133;P;k=c\a%}' secondary=${PS2-}
    PROMPT=$'%{\e]133;A\a%}'"$PROMPT$input"
    # set_prompt can run repeatedly, e.g. when changing the hostname alias.
    secondary=${secondary#"$continuation"}
    PS2="$continuation${secondary%"$input"}$input"
  fi
}

# Set a hostname alias for the prompt and the terminal title tmux sets.
# Args: $1 - alias to display (e.g., "short-host").
# Nothing in the repository calls it: a machine that wants an alias calls it
# from its own untracked fragment, such as interactive.d/99-local.sh.
set_hostname_alias() {
  HOSTNAME_ALIAS="$1"
  set_prompt "$1"
  if [ -n "$TMUX" ]; then
    tmux set -g @hostname_alias "$1" 2>/dev/null &|
  fi
  return 0
}

set_prompt
