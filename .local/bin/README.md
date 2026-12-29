# Base Local Commands

This directory contains thin, always-active command entry points. Reusable
implementation belongs in its owning repository or under
`~/.local/lib/dotfiles`.

- `git` routes paths in the home-backed client repository to its Git directory
  and passes ordinary repositories to system Git. Git is present in `base` for
  repository synchronization; global Git workflow configuration belongs to the
  `dev` profile.
- `clip` provides the base clipboard-history front door.
- `et` consults `ssh -G` before running the installed Eternal Terminal
  client. Direct connections and explicit routes keep their original
  arguments. A single SSH jump becomes `--jumphost`. The jump's SSH port
  and ET's `--jport` are separate. For a loopback SSH endpoint,
  `fwdports --et-route PORT` supplies the bootstrap host and ET server
  port. An unmapped port, arbitrary proxy command or multiple jumps
  require an explicit ET route or ordinary SSH. Use the native client's
  absolute path to bypass the launcher.
- `gh-set-token` replaces the account's stored GitHub token: hidden input,
  a check with GitHub, then `github-pat` and GitHub CLI's own login together.
- `shell-time` profiles Bash or Zsh startup.
- `browser-open` is `$BROWSER` on Linux hosts without a display, outside WSL
  and Termux (set in `env.d/70-platform.sh`, except in VS Code's integrated
  terminal). It opens `http`, `https`, and `mailto` links on the desktop
  running the terminal through `termnav open-url`. When that fails, it uses
  VS Code's opener if a live VS Code window owns the session and the tmux
  server was started from a VS Code terminal (its `bin/remote-cli` is on
  `PATH`); otherwise it shows the URL in a tmux message and on stderr. A URL
  on this host's loopback, such as a dev server or a sign-in that redirects
  to `localhost:PORT`, tries VS Code first because VS Code forwards the port;
  through termnav the message names the port to forward. Device-code
  sign-ins work unchanged. mosh drops the request silently.
- `dot-worktree-gc` deletes proven-merged branches and removes old worktrees
  across every managed clone, driving `git cleanup-repo` from git-tools; its
  implementation lives in `~/.local/lib/dotfiles/worktree-gc.sh`.

## Inspect coding agents

`agent-ps` lists your local coding agents by terminal, grouped by
multiplexer, session and workspace. It needs Linux with readable
`/proc` and Python 3.9 or newer. Herdr, Herdr Core and tmux are optional.
Agents without a known terminal appear under `standalone` by PID.
Use `--mux herdr`, `--mux hc`, `--mux tmux` or `--session NAME` to narrow
the report. The command never attaches to a terminal or starts a server.

`agent-ps --check` prints one line for each agent over 8 GB of resident
memory plus swap across its process tree, over 1 GB of transcript data,
or idle or done with more than 24 hours since known activity. Choose
limits with `--memory-gb`, `--transcript-gb` and `--idle-hours`.
GB is decimal. A tree includes all descendants, so totals can overlap
when one agent runs another. Sizes and activity use file metadata only.

`--json` returns an object with `agents` and `errors`. Each agent includes
`pid`, `mux`, `session`, `socket`, `workspace`, `place`, `name`, `agent`,
`status`, `memory_bytes`, `transcript_bytes`, `activity_seconds` and
`reasons`. Unavailable numbers are null. Unknown activity never triggers
an idle warning. Exit 0 means the report completed, even with findings.
Exit 1 means a requested tool was missing or the report was incomplete.
For example, `agent-ps --check --session sketch --idle-hours 12 --json`
uses a shorter idle limit for one session.

The `dot` command itself is not tracked here: Shdeps installs the standalone
Dot release and links its entry point into `~/.local/bin`.

Editor launchers and development commands are contributed by their owning
overlays or Shdeps repositories. Runtime-installed Shdeps links may also appear
in `~/.local/bin`, but they are not tracked here.
