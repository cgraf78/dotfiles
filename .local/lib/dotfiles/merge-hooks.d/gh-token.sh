# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return
dot_hook_source github-token.sh || return

# Credential-file lifecycle is independent of development tools and gh
# preferences. Only read local files: calling `gh auth token` can activate a
# keyring even without a prompt, so missing files or YAML tooling simply skip
# seeding. Shell startup never needs either gh or yq.
#
# Once the token file exists it is the source, and GitHub CLI's own copy
# follows it; see github-token.sh.

_gh_token_from_hosts() {
  local yq_bin="$1" hosts="$HOME/.config/gh/hosts.yml" token
  [[ -n "$yq_bin" && -f "$hosts" ]] || return 1

  token=$(
    "$yq_bin" eval \
      '[(."github.com".oauth_token // ""), (.["github.com"].users[]?.oauth_token // "")] | map(select(. != "" and . != "null")) | .[0] // ""' \
      "$hosts" 2>/dev/null
  ) || return 1
  [[ -n "$token" ]] || return 1
  printf '%s\n' "$token"
}

_gh_seed_token_file() {
  local yq_bin="$1" dst="$HOME/.config/gh/github-pat" token=""
  if [[ -f "$dst" ]]; then
    chmod 600 "$dst" 2>/dev/null || true
    return 0
  fi

  token=$(_gh_token_from_hosts "$yq_bin" || true)
  [[ -n "$token" ]] || return 0
  _github_token_write "$token" || true
}

merge() {
  _dot_tool_present gh-token || return 0
  local yq_bin=""
  # Existing files need only permission repair. A missing optional parser
  # leaves a missing token file untouched and never activates a keyring.
  if [[ ! -f "$HOME/.config/gh/github-pat" ]]; then
    yq_bin=$(_merge_hook_mikefarah_yq) || yq_bin=""
  fi
  _gh_seed_token_file "$yq_bin"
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
