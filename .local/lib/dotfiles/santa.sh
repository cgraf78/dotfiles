# shellcheck shell=bash
# Santa decides on a Mac which programs may start. It can refuse a new one until
# the user approves it, and starting that one then opens a dialog in the middle of
# somebody's work. So an update asks before it starts a new program. Only one that the
# user runs in a terminal starts a refused one, since nothing else opens the dialog.

# The program that _santa_allows found refused last.
_SANTA_REFUSED=''
# How long a started one may take. A test sets it, so as not to depend on the machine.
_SANTA_START_SECONDS=${_SANTA_START_SECONDS:-3}

# Print where Santa's own tool is. Fail on a host where no Santa decides.
_santa_tool() {
  local tool
  [[ $OSTYPE == darwin* ]] || return 1
  tool=$(command -v santactl) || tool=/usr/local/bin/santactl
  [[ -x $tool ]] && printf '%s\n' "$tool"
}

# Whether program $1 may start. Return 2 when Santa refuses it, and 3 when it gives
# no answer. Only a clear yes may start a program, but only a clear no is a reason
# to tell the user: a Santa that is busy answers the next time. A refused one is also
# in _SANTA_REFUSED.
_santa_allows() {
  local santactl decision limit=()
  [[ -x $1 ]] || return 0
  santactl=$(_santa_tool) || return 0
  # It takes 0.3 seconds. Perl is a time limit for a Santa that hangs.
  # shellcheck disable=SC2016 # Perl expands it.
  [[ ! -x /usr/bin/perl ]] || limit=(/usr/bin/perl -e 'alarm 10; exec @ARGV')
  decision=$(${limit[@]+"${limit[@]}"} "$santactl" fileinfo --key 'Expected Decision' "$1" 2>/dev/null) || :
  case $decision in
    Allowed* | Allowlist*) ;;
    Blocked* | Blocklist*)
      _SANTA_REFUSED=$1
      return 2
      ;;
    *) return 3 ;;
  esac
}

# Set REPLY to the note that an update opened Santa's window for tool $1.
_santa_note() {
  REPLY=${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/santa-window-$1
}

# For a Shdeps hook: open Santa's window for the refused program of tool $1, by starting
# that program. Fail without a window: in a status query, and in an update that nobody
# watches, which Shdeps knows from the terminal. The merge hooks have no terminal and
# read the note, then remove it. One that is still there is from this update, when dot
# replaced itself and began again, or from an interrupted one.
_santa_open_window() {
  local note
  [[ -n $_SANTA_REFUSED && -n ${SHDEPS_UPDATE_TXN_ID:-} ]] || return 1
  _santa_note "$1"
  note=$REPLY
  if [[ ${SHDEPS_HOOK_ATTENDED:-0} != 1 || ${SHDEPS_QUIET:-0} == 1 ]]; then
    rm -f -- "$note"
    return 1
  fi
  [[ -z $(find "$note" -mmin -5 2>/dev/null) ]] || return 0
  { mkdir -p -- "${note%/*}" && : >"$note"; } 2>/dev/null || return 1
  _santa_start "$_SANTA_REFUSED"
}

# Start program $1, which Santa kills. Should it hold the program until the user has
# decided, then a time limit inside that program would be held as well. So a parent
# kills it, and does not wait for its end. Shdeps waits for everything that has its
# descriptors, so the program gets none of them.
_santa_start() {
  local limit=()
  # shellcheck disable=SC2016 # Perl expands it.
  [[ ! -x /usr/bin/perl ]] || limit=(/usr/bin/perl -e '
    use POSIX ();
    my $seconds = shift;
    defined(my $pid = fork) or exit;
    if (!$pid) {
      POSIX::close($_) for 3 .. 255;
      exec @ARGV or POSIX::_exit(1);
    }
    $SIG{ALRM} = sub { kill KILL => $pid; exit };
    alarm $seconds;
    waitpid $pid, 0' "$_SANTA_START_SECONDS")
  # The braces also hide what Bash says about a killed program.
  { ${limit[@]+"${limit[@]}"} "$1" --version; } </dev/null >/dev/null 2>&1 || :
}

# Set REPLY to what the user can do about a refused program. $1 is 1 when this update
# opened its window. Shdeps shows only plain letters and punctuation.
_santa_advice() {
  if [[ $1 == 1 ]]; then
    REPLY='approve it in the Santa window, then run dot update again'
  else
    REPLY='run dot update in a terminal and approve it in the Santa window'
  fi
}

# For a merge hook: remove the note about tool $1, and set REPLY to 1 when there was one.
_santa_window_opened() {
  local note
  _santa_note "$1"
  note=$REPLY REPLY=0
  [[ -e $note ]] || return 0
  rm -f -- "$note"
  # shellcheck disable=SC2034 # For the caller.
  REPLY=1
}
