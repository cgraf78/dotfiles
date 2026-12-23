# shellcheck shell=bash
# Where this account's GitHub token is stored, for programs that read it when
# they run. The token itself is not exported: every process would inherit it,
# print it in dumps of its environment, and keep an old one after a change. gh
# has its own copy (see github-token.sh). A GH_TOKEN that a caller sets is left
# alone, and gh and shdeps prefer it.

if [ -f "$HOME/.config/gh/github-pat" ]; then
  # A path, not the credential: shdeps reads the file when it needs a token.
  _shell_env_set SHDEPS_GITHUB_TOKEN_FILE "${SHDEPS_GITHUB_TOKEN_FILE:-$HOME/.config/gh/github-pat}"
  # Keep a hand-written token owner-only, but repair the mode only in
  # interactive shells. env.d also loads in every non-interactive bash
  # (BASH_ENV) and zsh (~/.zshenv), where chmod would fork on each agent tool
  # call and script, and recurse without end under a test that shadows chmod
  # with a bash script; bash has no builtin to check the mode first. The
  # gh-token merge hook also repairs it on `dot update`.
  case $- in
    *i*) chmod 600 "$HOME/.config/gh/github-pat" 2>/dev/null || true ;;
  esac
fi
