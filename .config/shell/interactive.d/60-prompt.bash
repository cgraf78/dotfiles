# shellcheck shell=bash
# Bash prompt: command timing, PS1 with exit code.
# __git_prompt and color constants are defined in 59-prompt.sh (shared).

# Command timing.
# Registers with preexec_functions/precmd_functions so bash-preexec (loaded
# later in 70-integrations.bash) picks them up. A DEBUG trap covers the
# fallback for systems without bash-preexec; bash-preexec replaces the DEBUG
# trap on load, so there is no double-counting.
__cmd_time=""
# __cmd_line records that a command ran, so with bash-preexec __term_restore
# and __cmd_notify (59-prompt.sh) see each command once and never an empty
# Enter. bash-preexec also gives each precmd hook the command's exit status.
# The DEBUG-trap fallback has no preexec: it never notifies, PROMPT_COMMAND
# (set_prompt) passes it the status as $1, and it hands __term_restore that
# status at every prompt, an empty Enter included.
__prompt_preexec() {
  __cmd_start=$SECONDS
  __cmd_line=${1:-}
}
__prompt_precmd() {
  local rc=${1:-$?} elapsed=$((SECONDS - ${__cmd_start:-$SECONDS}))
  __cmd_start=$SECONDS
  if ((elapsed >= 2)); then
    # Pre-color with dim + \001/\002 wrappers so readline counts correctly.
    __cmd_time=$'\001\033[2m\002 '"${elapsed}s"$'\001\033[0m\002'
  else
    __cmd_time=""
  fi
  # Without bash-preexec nothing marks that a command ran, so the restore
  # keys off the status alone; repeating it on an empty Enter is harmless
  # because every reset it sends is idempotent.
  # shellcheck disable=SC2154  # __bp_imported is set by bash-preexec when it loads
  if [[ -n ${__cmd_line:-} || -z ${__bp_imported:-} ]]; then
    __term_restore "$rc"
  fi
  if [[ -n ${__cmd_line:-} ]]; then
    __cmd_notify "$elapsed" "$rc"
    __cmd_line=""
  fi
}
# Guard: raw += accumulates duplicates on re-source (no add-zsh-hook
# equivalent in bash).  Only append if not already present.
[[ " ${preexec_functions[*]} " != *" __prompt_preexec "* ]] && preexec_functions+=(__prompt_preexec)

# Inside a multiplexer, the terminal title labels the pane: tmux shows it in
# pane borders and window names. Publish each command line as it starts, so a
# transport such as `ssh metro` is labelled at once and a title left by an
# earlier program never outlives it. Apps that set their own title replace
# it, and the prompt resets it afterwards. Needs bash-preexec; without it the
# prompt reset still applies.
__title_preexec() {
  case $TERM in
    tmux* | screen*) ;;
    *) return 0 ;;
  esac
  local cmd=${1//[[:cntrl:]]/}
  printf '\033]2;%s\007' "${cmd:0:60}"
}
[[ " ${preexec_functions[*]} " != *" __title_preexec "* ]] && preexec_functions+=(__title_preexec)

# Needs bash-preexec for the output mark; prompt marks apply regardless.
[[ " ${preexec_functions[*]} " != *" __prompt_mark_preexec "* ]] && preexec_functions+=(__prompt_mark_preexec)
[[ " ${precmd_functions[*]} " != *" __prompt_precmd "* ]] && precmd_functions+=(__prompt_precmd)

# DEBUG trap: sets __cmd_start at the first command after each prompt.
# Guarded by __prompt_started so it fires only once per prompt cycle.
# bash-preexec replaces this trap when it loads.
__prompt_started=1
trap '[[ -z ${COMP_LINE:-} ]] && (( __prompt_started )) && { __cmd_start=$SECONDS; __prompt_started=0; }' DEBUG

# Set PS1 with exit status, user@host:path, git info, timing, and a second line.
# Line 1: dim user@host, bold-cyan path, colored git info, dim timing.
# Line 2: exit-colored $ (green on success, red on failure).
# Args: $1 - hostname to display (default: \h, the system hostname).
set_prompt() {
  local host="${1:-\\h}"
  # Capture exit code via PROMPT_COMMAND. __prompt_precmd runs here when
  # bash-preexec is absent; when present it already ran via precmd_functions.
  # Only set once — re-calls from overlay/local prompt overrides would clobber
  # hooks appended by 70-integrations.bash (direnv, zoxide, etc.).
  # shellcheck disable=SC2154  # __bp_imported is set by bash-preexec when it loads
  if [[ -z "${__prompt_cmd_set:-}" ]]; then
    PROMPT_COMMAND='__cmd_exit=$?; [[ -z ${__bp_imported:-} ]] && { __prompt_precmd "$__cmd_exit"; __prompt_started=1; }'
    __prompt_cmd_set=1
  fi
  # Exit code: bold red [N] only on failure; nothing on success.
  # \001/\002 wrappers inside the printf format let readline exclude the
  # escape sequences from visible line-length calculation.
  # shellcheck disable=SC2016  # PS1 intentionally contains literal command substitutions
  local exit_code='$( (( __cmd_exit )) && printf '"'"'\001\033[1;31m\002[%s]\001\033[0m\002 '"'"' "$__cmd_exit")'
  # Readline redraws only the final line on resize. Without a prompt marker
  # there, that line's `$` can overwrite a cell while still in input mode.
  local continuation=''
  if __prompt_marks_owner herdr || __prompt_marks_owner ghostty; then
    continuation='\[\e]133;P;k=c\a\]'
  fi
  PS1="${exit_code}"'\[\033[2m\]\u@'"$host"'\[\033[0m\]:\[\033[1;36m\]\w\[\033[0m\]$(__git_prompt)${__cmd_time}\n'"$continuation"'\[\033[01;$(( __cmd_exit ? 31 : 32 ))m\]\$\[\033[0m\] '
  # Set the terminal title at every prompt. Under tmux or screen this also
  # clears whatever title the last command's program left on the pane.
  case "$TERM" in
    xterm* | rxvt* | tmux* | screen*)
      PS1="\[\e]0;\u@$host: \w\a\]$PS1"
      ;;
  esac
  # Wrap marks so readline counts them as zero-width. Herdr and Core need the
  # input boundary and continuation marks to distinguish PS2 from input.
  if __prompt_marks_owner tmux; then
    PS1="\[\e]133;A\a\]$PS1"
  elif [[ -n $continuation ]]; then
    local input='\[\e]133;B\a\]' secondary=${PS2-}
    PS1="\[\e]133;A\a\]$PS1$input"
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
  # shellcheck disable=SC2034  # used by interactive sessions and tmux integrations
  HOSTNAME_ALIAS="$1"
  set_prompt "$1"
  if [ -n "$TMUX" ]; then
    tmux set -g @hostname_alias "$1" &>/dev/null &
    disown 2>/dev/null
  fi
  return 0
}

set_prompt
