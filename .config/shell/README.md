# Base Shell Configuration

The top-level shell files are thin loaders. Ordered fragments under `env.d/`
and `interactive.d/` contain the always-active shell policy, while selected
overlays add editor, development, or private fragments at their own ordering
points.

Base owns PATH construction, platform detection, aliases, prompt setup,
terminal navigation, SSH helpers, Dot helpers, marks, and cached loading of
base dependency APIs. Overlay fragments choose a prefix relative to the base
fragments they must follow or precede: private overlays usually use `80-` or
later, editor and development overlays interleave with base at deliberate
points (for example `57-`, `60-`, and `70-`), and early bootstrap fragments
may use a low prefix such as `05-` or `10-`.

Files ending in `.sh` are shell-neutral, `.bash` files load only in Bash, and
`.zsh` files load only in Zsh. Keep startup work cheap and use the shared
tool-initialization cache for generated shell code.

## Long-command bells

The prompt rings through `term-notify-sound` when a command completes in a
background tmux or Herdr pane. Set `PROMPT_NOTIFY_SECONDS` to change the
threshold from 30 seconds, or to 0 to turn it off. Tmux can also tell
whether the outer terminal is focused. Herdr only reports its selected
pane, so that pane stays silent even if the outer terminal is unfocused.

Herdr Core terminals load the managed Bash preexec integration and emit
prompt-boundary marks in Bash and Zsh. Core has native agent status and
notifications in its clients; long-command focus-aware bells still use the
tmux and Herdr integration described above.

## GitHub Authentication

The first line of the optional local `~/.config/gh/github-pat` file is this
account's GitHub token. The file is local credential state and must never be
committed. No shell exports the token, because every process would inherit it and
show it in dumps of its environment. Programs read it when they run instead:

- `gh` uses its own login, `hosts.yml` or a keyring. `gh-set-token` and the
  `gh-token` merge hook copy the file into an existing `hosts.yml` login; they
  do not create one. Where `gh` still does not use the new token after that,
  `gh-set-token` signs it in through `gh auth login`: into `hosts.yml`, or into
  the system's keychain when an old login there would win, and then says so. It
  keeps the Git protocol that `gh` was set to, and leaves a login of another
  account alone.
- shdeps reads the file that `SHDEPS_GITHUB_TOKEN_FILE` names;
  `env.d/60-github.sh` sets that path. Without a token, scheduled `dot update`
  runs make anonymous GitHub API calls, which share one 60-per-hour quota per
  public IP. Each account reads its own file, so root's crontab needs
  `/root/.config/gh/github-pat`.
- Git over HTTPS uses the credential helper described below.

A `GH_TOKEN` that you set yourself wins for `gh` and shdeps, not for the Git
credential helper. `GH_TOKEN=$(gh auth token) command` hands the stored token to
a program that knows only the variable.

To replace the token, run `gh-set-token` in a terminal. It asks for the new
one without showing it, checks it with GitHub, and stores it in this file and in
GitHub CLI's own login. Add `--repo OWNER/NAME` for each private repository it
must be able to read. In an interactive shell it also drops a `GH_TOKEN` or
`GITHUB_TOKEN` that the terminal still had. Nothing is left to do after a run
that ends with "Nothing more is needed".

The base `gh-token` merge hook preserves an existing token file and repairs its
mode to `0600` during `dot update`. When the file is missing, it seeds it with
the token of the active account in GitHub CLI's local `hosts.yml`. A missing
file, an active account without a token there (as with a keyring), or a layout
it does not read skips seeding quietly. Once the file exists, the hook copies
its token into `hosts.yml` when that file changed, because `gh` cannot read
`github-pat`. It never copies the other way: `gh auth login` stores a broad
token that must not replace a deliberately narrow one. A token in `hosts.yml`
that did not come from the file is kept and reported once. So is the file as a
whole when `gh` knows several accounts, because nothing says whose token the
file then holds. Base does not install `gh` or `yq` for this integration, and
neither shell startup nor the seed hook invokes `gh auth token` or accesses a
keyring. Interactive shells also repair the file's mode; non-interactive shells
avoid spawning `chmod` on every command.

Accounts whose `github-transport` policy selects HTTPS also authenticate Git
with this file, through the credential helper that hook registers; see
`~/.config/dot/merge-hooks.d/github-transport/README.md`. Git then needs no SSH
key registered with GitHub, so give such an account a read-scoped token.

The development overlay owns GitHub CLI preferences. Authentication availability
does not depend on selecting the development profile.

## Environment Ownership

`env.d/` loads in two modes. Interactive and login shells are authoritative
and re-apply every dotfiles value, because a new tmux pane inherits the tmux
server's possibly stale global environment. That covers `~/.zshrc`,
`~/.zprofile`, and `~/.bashrc` in an interactive or login bash, including
login shells such as `bash -lc` and `zsh -lc`. Every other shell is fill-only:
a value the caller passed down, even an empty one, wins, so
`EDITOR=vim bash -c ...` and a venv-first `PATH` survive nested scripts and
hooks. That covers `BASH_ENV` and `~/.zshenv` (through
`env-noninteractive.sh`) and the non-interactive, non-login bash that reads
`~/.bashrc` in place of `BASH_ENV` when its stdin is a socket (agent tool
shells) or sshd started it (`ssh host cmd` with bash as the login shell). With
zsh as the login shell, `ssh host cmd` reads only `~/.zshenv`. Shell-local
state such as functions, `shopt`/`setopt`, and system rc bootstraps loads in
every shell regardless of mode.

Cron jobs are fill-only children too. The cron merge hook writes `SHELL` (an
absolute bash) and `BASH_ENV` (this loader) into the managed crontab block
ahead of its `PATH` at the top of the crontab, so managed and subsequent
unmanaged jobs see the same `env.d` values as agent and script shells instead
of cron's bare `/bin/sh` environment. Later unmanaged assignments may override
these values for subsequent jobs. The crontab's `PATH`
arrives as an inherited value. When bash or the loader is missing, the hook
leaves cron on its default shell.

Because nested shells load `env.d/` too, the loader suspends `set -u` while
it runs and restores the caller's setting afterwards: a `bash -u` or
`bash -euo pipefail` script would otherwise print "unbound variable" from
system rc code a fragment sources. A child that inherits `BASH_ENV` but runs
with a `HOME` lacking dotfiles (test fixtures) skips `env.d/` silently.

It also suspends `set -x`, so `bash -x script` shows the script and not a
thousand lines of `env.d/`, which would include exported credentials. To trace
`env.d/` itself, set `SHELL_LOADER_TRACE=1`; do not share that output.

Commands that tmux launches itself (`tmux new-window cmd`, `split-window cmd`,
`display-popup cmd`, `run-shell`, hooks) run under a non-interactive shell, so
they keep tmux's global environment as it was when the server started or last
updated it, stale values included. Run such a command through a login or
interactive shell (`zsh -lc cmd`) when it needs fresh dotfiles values, or
refresh tmux with `tmux set-environment -g NAME VALUE`.

Export dotfiles-owned values with `_shell_env_set NAME VALUE` from
`shell-loader.sh` instead of `export`. It tracks the names it exported during
the load, so a later fragment can still replace an earlier fragment's value;
every env.d writer of a managed name must therefore use it, because a plain
export from an earlier fragment looks inherited. Keep `${NAME:-default}` for
values that should yield to an existing value in every mode. For custom logic,
`_shell_env_inherited NAME` succeeds only in a fill-only load when the caller
passed NAME down. Overlay fragments must also work on a base checkout without
the helpers:

```sh
command -v _shell_env_set >/dev/null 2>&1 ||
  _shell_env_set() { export "$1=$2"; }
```

`~/.local/lib/dotfiles/tests/shell-loader-test` enforces this for base
fragments and fails on a plain `export NAME=value`; overlay suites should check
their own fragments the same way.

`env.d/90-path.sh` applies the same rule to `PATH`: authoritative shells put
managed directories first, while fill-only shells keep the inherited order,
insert missing managed directories just before the first system or host
package directory (`/usr/local`, Homebrew), append entries fragments added,
drop `.` (like the empty entry, which every shell drops), and never duplicate
entries.
