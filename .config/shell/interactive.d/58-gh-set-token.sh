# shellcheck shell=bash
# Replace the stored GitHub token, then drop the one this terminal may still
# have: gh and shdeps would prefer it, and no command can take a variable from
# the shell that started it.
gh-set-token() {
  GH_SET_TOKEN_SHELL=1 command gh-set-token "$@" || return
  case " $* " in *' -h '* | *' --help '*) return 0 ;; esac
  if [[ -n ${GH_TOKEN-}${GITHUB_TOKEN-} ]]; then
    unset GH_TOKEN GITHUB_TOKEN
    echo 'Dropped the GitHub token that this terminal still had.'
  fi
}
