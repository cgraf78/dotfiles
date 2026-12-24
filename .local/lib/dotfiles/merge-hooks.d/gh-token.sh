# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source github-token.sh || return

# Credential-file lifecycle is independent of development tools and gh
# preferences. Only read local files: calling `gh auth token` can activate a
# keyring even without a prompt, so an account whose token gh keeps in
# a keyring is not seeded.
#
# Once the token file exists it is the source, and GitHub CLI's own copy
# follows it; see github-token.sh.

# Create a missing token file from the token of gh's active account. The token of
# another account is never taken in its place: git and shdeps would then act as
# the wrong user.
_gh_seed_token_file() {
  # The reader sets all four; only the active token is needed here.
  # shellcheck disable=SC2034
  local text REPLY_active REPLY_user REPLY_accounts REPLY_text
  if [[ -f "$_GITHUB_TOKEN_FILE" ]]; then
    chmod 600 "$_GITHUB_TOKEN_FILE" 2>/dev/null || true
    return 0
  fi

  [[ -f "$_GITHUB_TOKEN_HOSTS" ]] || return 0
  text=$(cat "$_GITHUB_TOKEN_HOSTS" 2>/dev/null) || return 0
  _github_token_hosts "$text" || return 0
  [[ -n "$REPLY_active" ]] || return 0
  _github_token_write "$REPLY_active" || true
}

merge() {
  _dot_tool_present gh-token || return 0
  _gh_seed_token_file
  _gh_follow_token_file
}

# Report what needs a person, and never fail the update for it: `gh` keeps
# working with the token it has.
_gh_follow_token_file() {
  local outcome
  _github_token_sync_hosts && return 0
  outcome=$REPLY
  [[ $outcome == failed ]] || _github_token_news "$outcome" || return 0
  case $outcome in
    other)
      dot_hook_warn "    warning: gh stores a different GitHub token than ~/.config/gh/github-pat, so it was left alone. That is fine for a separate gh login; to use one token for both, run set-github-token"
      ;;
    unreadable)
      dot_hook_warn "    warning: ~/.config/gh/hosts.yml cannot be read by this hook, so gh keeps the token it has"
      ;;
    *)
      dot_hook_warn "    warning: could not copy the GitHub token to ~/.config/gh/hosts.yml, so gh keeps the token it has"
      ;;
  esac
}
