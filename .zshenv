# ~/.zshenv: runs for every zsh invocation (login, interactive, scripts).
# Login zsh loads env.d through ~/.zprofile, and interactive non-login zsh
# loads it through ~/.zshrc. Non-login non-interactive zsh has no later startup
# hook, so delegate to the same lightweight loader that bash gets through
# BASH_ENV.
if [[ ! -o interactive && ! -o login ]] &&
  [[ -f "$HOME/.config/shell/env-noninteractive.sh" ]]; then
  . "$HOME/.config/shell/env-noninteractive.sh"
fi

# Ubuntu's /etc/zsh/zshrc runs `compinit` before ~/.zshrc can add our completion
# folders, unless this is set. 70-integrations.zsh starts completion instead.
skip_global_compinit=1
