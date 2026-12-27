# shellcheck shell=bash
# Santa decides on a Mac which programs may start. It can refuse a new one until
# the user approves it, and starting that one then opens a dialog in the middle of
# somebody's work. So an unattended update asks before it starts a new program.

# Print where Santa's own tool is. Fail on a host where no Santa decides.
_santa_tool() {
  local tool
  [[ $OSTYPE == darwin* ]] || return 1
  tool=$(command -v santactl) || tool=/usr/local/bin/santactl
  [[ -x $tool ]] && printf '%s\n' "$tool"
}

# Whether program $1 may start. Return 2 when Santa refuses it, and 3 when it gives
# no answer. Only a clear yes may start a program, but only a clear no is a reason
# to tell the user: a Santa that is busy answers the next time.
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
    Blocked* | Blocklist*) return 2 ;;
    *) return 3 ;;
  esac
}
