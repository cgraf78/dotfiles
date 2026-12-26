# shellcheck shell=bash
_HC_LOCK=${BASH_SOURCE[0]%/*}/hc-stack-build.lock
# shellcheck source=/dev/null
. "$HOME/.local/lib/dotfiles/hc-stack-install.sh" || return
