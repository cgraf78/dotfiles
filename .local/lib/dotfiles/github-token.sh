# shellcheck shell=bash
# github-token.sh — the account's stored GitHub token.
#
# `~/.config/gh/github-pat` is the single source. GitHub CLI cannot read that
# file: it keeps its own copy in `hosts.yml`, which goes stale when the token is
# replaced. This library copies the file into `hosts.yml`, never the other way:
# `gh auth login` stores a broad login token there, and that must not replace a
# deliberately narrow one.
#
# The `gh-token` merge hook and `gh-set-token` source this file. Nothing here
# prints a token or puts one in an argument list. Sourcing it
# only defines functions and two paths.

_GITHUB_TOKEN_FILE="$HOME/.config/gh/github-pat"
_GITHUB_TOKEN_HOSTS="$HOME/.config/gh/hosts.yml"

# Set REPLY to the stored token: the file's first line without a carriage
# return. Fails when there is none, or when the line could not be a token.
_github_token_read() {
  REPLY=''
  # A regular file only: opening a FIFO could wait forever.
  [[ -f $_GITHUB_TOKEN_FILE && -r $_GITHUB_TOKEN_FILE ]] || return 1
  IFS= read -r REPLY <"$_GITHUB_TOKEN_FILE" || [[ -n $REPLY ]] || return 1
  REPLY=${REPLY%$'\r'}
  _github_token_plausible "$REPLY"
}

# Letters, digits, `_`, `.` and `-` cover every GitHub token format. The value
# goes unquoted into YAML and into an HTTP header, so nothing else may pass.
_github_token_plausible() {
  case $1 in '' | *[!A-Za-z0-9_.-]*) return 1 ;; esac
}

# Replace the file $1 with standard input, private from the first byte. The old
# content survives every failure.
_github_token_publish() {
  local dst=$1 tmp
  # mv would put the file into a directory of that name, and every run another.
  [[ ! -d $dst ]] || return 1
  mkdir -p "${dst%/*}" || return 1
  # mktemp creates the file with mode 600 whatever the umask is.
  tmp=$(mktemp "${dst%/*}/.${dst##*/}.XXXXXX") || return 1
  if cat >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$dst"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Store token $1. A linked token file is refused: renaming over the link would
# leave the old token in the file it points at.
_github_token_write() {
  _github_token_plausible "$1" || return 1
  [[ ! -L $_GITHUB_TOKEN_FILE ]] || return 1
  printf '%s\n' "$1" | _github_token_publish "$_GITHUB_TOKEN_FILE"
}

# Set REPLY to the path of record $1: `copied` is the value last copied into
# `hosts.yml`, `reported` the foreign value last warned about. Only a hash is
# kept, so a record is no second place to leak a token from.
_github_token_record_path() {
  REPLY=${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/github-token-$1.sha256
}

_github_token_hash() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(printf '%s' "$1" | sha256sum) || return 1
  else
    out=$(printf '%s' "$1" | shasum -a 256 2>/dev/null) || return 1
  fi
  REPLY=${out%% *}
  [[ ${#REPLY} -eq 64 ]]
}

# Whether record $1 names token $2.
_github_token_recorded() {
  local hash
  _github_token_hash "$2" || return 1
  hash=$REPLY
  _github_token_record_path "$1"
  [[ -r $REPLY && $(<"$REPLY") == "$hash" ]]
}

_github_token_record() {
  local hash
  _github_token_recorded "$1" "$2" && return 0
  _github_token_hash "$2" || return 1
  hash=$REPLY
  _github_token_record_path "$1"
  printf '%s\n' "$hash" | _github_token_publish "$REPLY"
}

# Read the layout GitHub CLI writes for github.com, and nothing cleverer:
#
#   github.com:
#       users:
#           NAME:
#               oauth_token: TOKEN
#       user: NAME
#       oauth_token: TOKEN
#
# The text of the file is $1. Sets REPLY_active to the active account's token
# (empty when gh keeps none here, as with a keychain), REPLY_user to its name, and
# REPLY_accounts to the number of accounts. With $2 and $3, also sets REPLY_text to the text with every
# token $2 in that section replaced by $3; another account's different token
# stays. Fails when the section holds a token in a form this does not read. No
# YAML parser is used: base does not install one.
_github_token_hosts() {
  local text=$1 old=${2-} new=${3-} line key value indent
  local entry='^([[:space:]]+)([^[:space:]:#]+):[[:space:]]*(.*)$'
  local section=0 child='' account='' users=0 tokens='' found=0
  REPLY_active='' REPLY_user='' REPLY_accounts=0 REPLY_text=''
  while IFS= read -r line; do
    if [[ $line == [![:space:]#]* ]]; then
      section=0
      case $line in
        # A one-line mapping hides its token from the block reader below.
        *github.com*oauth_token*) return 1 ;;
        github.com:* | \"github.com\":* | \'github.com\':*) section=1 ;;
      esac
    elif ((section)) && [[ $line =~ $entry ]]; then
      indent=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]} value=${BASH_REMATCH[3]%$'\r'}
      [[ -n $child ]] || child=$indent
      # An unquoted null is YAML for no value, not a token of that name.
      case $value in null | Null | NULL | '~') value='' ;; esac
      _github_token_unquote "$key" && key=$REPLY
      _github_token_unquote "$value" && value=$REPLY
      if [[ $indent == "$child" ]]; then
        users=0
        case $key in
          users) users=1 ;;
          user) REPLY_user=$value ;;
          oauth_token) REPLY_active=$value ;;
        esac
      elif ((users)) && [[ -z $value && $key != oauth_token ]]; then
        account=$key
        REPLY_accounts=$((REPLY_accounts + 1))
      fi
      if [[ $key == oauth_token && -n $value ]]; then
        _github_token_plausible "$value" || return 1
        found=1
        [[ $indent == "$child" ]] || tokens+="$account $value"$'\n'
        [[ -z $old || $value != "$old" ]] || line="${indent}oauth_token: $new"
      fi
    fi
    REPLY_text+=$line$'\n'
  done <<<"$text"
  if [[ -z $REPLY_active ]]; then
    while read -r account value; do
      [[ -z $REPLY_user || $account != "$REPLY_user" ]] || REPLY_active=$value
    done <<<"$tokens"
  fi
  # Tokens without a named account: do not guess which is in use.
  [[ -n $REPLY_active || -n $REPLY_user || $found == 0 ]]
}

# Set REPLY to $1 without the quotes around it.
_github_token_unquote() {
  REPLY=$1
  case $1 in
    \"*\") REPLY=${1#\"} REPLY=${REPLY%\"} ;;
    \'*\') REPLY=${1#\'} REPLY=${REPLY%\'} ;;
  esac
}

# Copy the stored token into `hosts.yml` when gh keeps one there. $1 is the
# GitHub account the token belongs to, when the caller asked GitHub. Without it,
# only a token that was copied from here is replaced, and only when gh knows one
# account. Set REPLY to what happened:
#   none       no stored token, or gh keeps none in this file; nothing to do
#   same       both already hold it
#   copied     `hosts.yml` now holds it
#   other      `hosts.yml` holds a token this may not replace; kept
#   unreadable the file cannot be read, or has a layout this does not read; kept
#   failed     it could not be written, or changed meanwhile; kept
# Returns nonzero for the last three.
_github_token_sync_hosts() {
  local login=${1-} token current text
  local REPLY_active REPLY_user REPLY_accounts REPLY_text
  if [[ ! -e $_GITHUB_TOKEN_HOSTS ]] || ! _github_token_read; then
    REPLY=none
    return 0
  fi
  token=$REPLY
  # Renaming over a link would cut it off from the file it points at.
  if [[ ! -f $_GITHUB_TOKEN_HOSTS || -L $_GITHUB_TOKEN_HOSTS ]] ||
    ! text=$(cat "$_GITHUB_TOKEN_HOSTS" 2>/dev/null) || ! _github_token_hosts "$text"; then
    REPLY=unreadable
    return 1
  fi
  current=$REPLY_active
  if [[ -z $current ]]; then
    REPLY=none
    # Its token is elsewhere, as in a keychain, but the account is known.
    [[ -n $login && -n $REPLY_user && ${REPLY_user,,} != "${login,,}" ]] || return 0
    REPLY=other
    return 1
  fi
  if [[ $current == "$token" ]]; then
    # Without a record the next replacement is reported instead of copied.
    _github_token_record copied "$token" || true
    REPLY=same
    return 0
  fi
  # GitHub account names ignore case.
  if [[ -n $login ]]; then
    [[ -z $REPLY_user || ${REPLY_user,,} == "${login,,}" ]]
  else
    [[ $REPLY_accounts -le 1 ]] && _github_token_recorded copied "$current"
  fi || {
    REPLY=other
    return 1
  }
  # The copy is made from one complete read. A file that gh changed since then
  # is left for the next run.
  if _github_token_hosts "$text" "$current" "$token" &&
    [[ $(cat "$_GITHUB_TOKEN_HOSTS" 2>/dev/null) == "$text" ]] &&
    printf '%s' "$REPLY_text" | _github_token_publish "$_GITHUB_TOKEN_HOSTS"; then
    _github_token_record copied "$token" || true
    REPLY=copied
    return 0
  fi
  REPLY=failed
  return 1
}

# Whether outcome $1 of the last sync is news about this `hosts.yml`, and
# remember it. A separate gh login or an unusual layout is allowed, so one notice
# is enough.
_github_token_news() {
  local text
  text=$(cat "$_GITHUB_TOKEN_HOSTS" 2>/dev/null) || text=''
  _github_token_recorded reported "$1:$text" && return 1
  _github_token_record reported "$1:$text" || true
}
