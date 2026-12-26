# zsh-atuin-exit.zsh — end a shell without waiting for Atuin to save `exit`.
#
# Atuin saves a command before it runs, and the shell waits for that: about 80 ms
# on macOS. After `exit` nobody needs the wait, so save that one while the shell
# ends. The shell still waits for a small `sh`, which ignores the hangup of the
# closing terminal first and then starts Atuin: from its first moment on, the
# process that saves is safe. zsh cannot do this itself, since before 5.9 it
# passes on no ignored signal. No descriptor of the terminal goes along, which
# would hold it open.
#
# Source this after Atuin's own setup. It replaces Atuin's hook only where it
# knows what the hook runs, and keeps the original as `_atuin_preexec_wait`. The
# hook of a version that is not listed here stays as it is: `exit` waits as ever,
# nothing is lost, and `dot doctor`, which looks for `_atuin_preexec_wait`, warns.

case "${functions[_atuin_preexec]-}" in
  # Up to 18.12, and up to 18.17.
  *'=$(atuin history start -- "$1")'* | *'=$(atuin history start -- "$1" 2>/dev/null)'*)
    typeset -ga _atuin_start_options=()
    ;;
  # Since 18.18.
  *'=$(ATUIN_SHELL=zsh atuin history start --hook -- "$1" 2>/dev/null)'*)
    typeset -ga _atuin_start_options=(--hook)
    ;;
  *) return 0 ;;
esac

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
          # Versions without `--hook` ignore ATUIN_SHELL here.
          sh -c 'trap "" HUP
            ATUIN_SHELL=zsh atuin history start "$@" </dev/null >/dev/null 2>&1 &' \
            sh "${_atuin_start_options[@]}" -- "$1"
          return
        fi
        ;;
    esac
  fi
  _atuin_preexec_wait "$@"
}
