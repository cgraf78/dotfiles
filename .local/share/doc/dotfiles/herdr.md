# Herdr TUI alongside tmux

For the independent Core backend and hc-tui client, see
[Herdr Core and hc-tui](herdr-core.md).

Dotfiles installs Herdr on supported hosts, and tmux is the default. Nothing
starts a Herdr server until you choose to use it, for one command or as the
default of a machine. Agents run under your normal user account on the destination host.
A WezTerm client on another OS needs only SSH to connect.

## Install and update

Run this as the user who will run Herdr, not as root:

```sh
dot update
dot doctor
```

The base Shdeps manifest and merge hook cover x86-64 and ARM64 Linux, WSL,
and macOS. Root and Termux are excluded. A pre-existing Herdr command in the
Shdeps bin directory is retained if it already matches the pinned asset.
If it does not match, the installer reports the collision and leaves it
untouched. `dot doctor` reports the executable actually picked from `PATH`,
missing prerequisites, and whether the config is managed, without starting a
server. When a cached Termnav release doesn't yet ship the Herdr key profile,
`dot update` leaves the config unchanged. Run `dot update -f` to refresh it
immediately. If you've disabled Dot's dependency provider, update still works
without Herdr or Termnav, but you'll need to supply both tools to use this setup.

### Apply changes to running sessions

`dot update` publishes the binary and validated config without restarting a
session. When the config changes, it reloads running local Herdr sessions in
the managed config directory. A byte-identical update leaves sessions alone
unless this is the first Pane Identity install or the update was forced with
`dot update -f`. No session is started or stopped. With
`DOTFILES_KEEP_SESSIONS=1`, no session is reloaded either. For a manual reload,
use **Reload config** in the client menu or use the exact session name:

```sh
herdr --session NAME server reload-config
```

If you only need a fresh client, detach and attach again. Replacing the Herdr
binary on disk does not replace a running server. Do not stop it to apply a
routine update. Wait until its agents and shells have finished if you need to
replace the server itself.

### Keep or adopt an existing config

`dot update` adopts an existing regular `config.toml` automatically. It
validates the merged result with Herdr, saves the original bytes in
`local.toml`, and then publishes the managed config. Future updates use
`local.toml` for host-local settings. Edit that file, not the generated config.
An explicit local theme takes precedence over the native theme picker on
future updates. Remove the local theme section to let the picker manage it.
Without local settings the generated profile disables first-run onboarding.

The hook leaves the original untouched if the config is a symlink, if
`local.toml` already has different content, or if the candidate fails
validation. The Termnav profile owns `[keys]`, so local key tables may need
reconciling. Back up both files before resolving a conflict and re-run
`dot update`. Update logs do not include the contents of local settings.

## Attach and switch projects

Use `ds --mux herdr` for the local session named `ds` or `ds --mux herdr :NAME`
for another name. `ds --mux herdr HOST:NAME` does the same on another host over
its configured transport, including ET, and `ds --mux herdr -l HOST` lists what
runs there. Both ends need an up-to-date `ds`, and Herdr must be installed on the
destination.

To make Herdr the default of a machine, set `DOTFILES_MUX=herdr` there. The
machine that holds a session decides, not the one you call from: `ds nas`, a
plain `ssh nas` with automatic attach and `ds` typed on it all open the same one,
and so do `ds -l nas` and `ds -k nas:NAME`. An explicit `--mux` always wins, and
inside a multiplexer a local `ds` stays in it.

The base sets `DOTFILES_MUX=tmux` in `~/.config/shell/env.d/50-core.sh` and keeps
a value that is already there. Set yours in a fragment that loads before it, such
as `~/.config/shell/env.d/40-local-mux.sh`:

```sh
_shell_env_set DOTFILES_MUX "${DOTFILES_MUX-herdr}"
```

SSH agent forwarding follows the newest client only when `ds` starts or
attaches the session: `ds` hands Herdr its stable agent link
(`~/.ssh/auth_sock`) instead of the connection's own socket, so panes keep a
working agent after that connection ends. A Herdr server started directly with
`herdr` keeps the agent socket of the client that started it.
`ds agent-link status` shows the link and whether its agent answers.

Open a plain SSH login with `sshn HOST`, or disable automatic attach for a normal
SSH login with `NO_TMUX=1` where that environment variable is already passed.
From the plain shell, run:

```sh
herdr session attach ds
```

Replace `ds` with another name to use a separate Herdr session. Start with one
workspace and use tabs for projects or agents. Herdr's native next and previous
tab controls are `Ctrl+B` then `n` or `p`; use its workspace controls only for
extra groups of tabs. After `Ctrl+B`, press `"` to split below, `%` to split
right, `,` to rename the tab, `Ctrl+A` for Go To, or `{` / `}` to reorder the
current tab. `Ctrl+h/j/k/l` moves among Herdr panes and Neovim splits when
the released Termnav editor adapter is loaded. These bindings use Herdr's
native actions. Use Herdr's and WezTerm's own tab controls separately.
Seamless tab handoff across Neovim, Herdr, and WezTerm needs client support
stock Herdr does not yet provide. Nested multiplexers are also outside this
integration.

### Common tmux tasks in Herdr

| In tmux | In Herdr |
| --- | --- |
| One session, a window per project or agent | One named session, one workspace to start, a tab per project or agent. `Ctrl+B c` creates a tab, `Ctrl+B Shift+N` creates a workspace, and `Ctrl+B w` opens the workspace picker. |
| Start an agent with a scratch shell beside it | Create a tab and split right with `Ctrl+B %`. Move back left with `Ctrl+h` or click that pane, then run the agent. Starting it inside the shell means you get the shell back when it exits. |
| Find an agent or pane | Use `Ctrl+B Ctrl+A` for Go To and the built-in agent status. With an up-to-date Termnav key profile, `Ctrl+B Shift+Left` and `Ctrl+B Shift+Right` cycle through existing agents across workspaces. This is not tmux's cross-session attention ranking. |
| Open a project worktree or a temporary shell | With an up-to-date key profile, `Ctrl+B Alt+o` opens an existing linked Git worktree from the main checkout. `Ctrl+B g` opens a scratch login shell and `Ctrl+B Shift+g` opens lazygit if installed. |
| Make a split easier to read | Use `Ctrl+B z` to zoom the active pane, then press it again to restore the split. A narrow terminal uses compact navigation but does not stack a side-by-side split. Zoom is shared by clients on that tab. It leaves both panes running and does not change other tabs. |
| Copy from scrollback | `Ctrl+B [` enters copy mode. `v` starts a selection and `y` copies it. Herdr sends the text via OSC 52. |
| Copy the last command and its output | `Ctrl+B o` copies one command. `Ctrl+B Shift+O` asks how many, then copies those commands and their output oldest first. |
| Use the mouse | Click a pane to focus, or right-click for the native pane menu. Keep mouse support on. For an app that needs right-click itself, set that exact pane's Right-click input policy instead of changing every pane. |
| Screenshot paste through Termnav or prompt-mark navigation | Keep tmux for those workflows. Ordinary terminal text paste and Herdr's scrollback search still work. |

Command copy uses the prompt boundaries published by the Dotfiles Bash and
Zsh prompts. It works with the managed Herdr build and current Termnav profile
without an extra setting. After updating, try it in a fresh named Herdr session
so both the server and its new shell use the updated code. If the worktree
shortcut still uses `Shift+O`, use `dot update -f` to refresh the Termnav profile.
Copy considers prompt-delimited blocks in the last 10,000 rendered rows.
It excludes the current prompt or a running command. Like the tmux shortcut,
it can include typed input abandoned before the next prompt. The terminal
you press the shortcut in receives the copy via OSC 52.

Herdr copies a mouse selection on release by default. If you prefer tmux's
explicit copy, set `copy_on_select` in the `[ui]` table of `local.toml`.
Only add the table header if it is not there yet.

```toml
[ui]
copy_on_select = false
```

Run `dot update` to regenerate the managed config, then reload the intended
session as described above. Drag to select and press Ctrl+C to copy.
Clipboard delivery depends on the terminal honoring OSC 52.

When a phone and a desktop both type in the same tab, the active client
can resize the shared terminal. Neovim or other apps may reflow when
control changes hands. Use another tab if both views need independent
sizes while you work.

The managed profile starts Herdr clients with the sidebar collapsed unless
the client has saved a different choice. Press `Ctrl+B b` to toggle it;
Herdr remembers the choice for that connection. To default to expanded on
a host, set `sidebar_start_collapsed = false` under `[ui]` in `local.toml`.
The default applies on the next attachment, not to clients already attached.

`Ctrl+B c` opens a new tab at once, as in tmux, and `Ctrl+B ,` names it later.
To be asked for a name first, set `prompt_new_tab_name = true` under `[ui]` in
`local.toml`.

The Agents panel sorts by priority by default so agents that need attention
are easier to find. To group the panel by workspace instead, set
`agent_panel_sort = "spaces"` under `[ui]` in `local.toml`. This does not
reorder the project's tabs.

The managed Herdr profile uses distinct agent status symbols and shows agent
notifications inside Herdr. Set `status_indicators` under `[ui]` or
`delivery` under `[ui.toast]` in `local.toml` to override either
preference independently. Existing
`[ui.toast]` `enabled` settings are also respected. Other UI settings do not
suppress these defaults.

Herdr defaults to **Terminal** in its Theme settings. This follows the
outer terminal's ANSI palette, foreground, and background, so it picks up
Night Owl in the managed WezTerm setup. In other clients it follows their own
palettes. Stock Herdr's picker only lists built-in themes, so use **Terminal**
to return to Night Owl. Managed Terminal matches the inactive tabs to the
navy strip behind them, leaving the selected tab accented. Herdr shares
these colors with other interface elements and across
live theme previews. If you save another built-in theme, the next
`dot update` preserves your choice and removes the Terminal-only colors from
the config. Reload it in Herdr to apply the change to the running session.
If a Herdr version no longer recognizes the chosen theme, it falls back to
**Terminal**.

To pin a theme or add exact Herdr-only color overrides on one host, put its
native `[theme]` or `[theme.custom]` settings in `local.toml`. That file takes
precedence over Settings on the next `dot update`. Herdr applies shared
custom color tokens over every built-in. Omit those overrides if you want
unmodified previews. See [Herdr theme configuration](https://herdr.dev/tui/docs/configuration/#theme).

Detach with `Ctrl+B` then `d` in the managed profile, or `Ctrl+B` then `q` in
stock Herdr. Detaching leaves agents and shells running. `herdr --session
NAME server stop` is different. It ends processes in that named session, so
use it only when you're done with them.
Exiting the final pane creates a default workspace. To stop the server from
an outer shell, use `ds --mux herdr -k --target NAME`. Check the running
session inventory with `ds --mux herdr -l` before starting it again with an
updated binary.

On a Moshi-connected host with hooks installed, launch the agent directly in a
Herdr pane. Reconnect to the same host in Moshi, choose the named session in its
Herdr picker, then open that pane's Chat View. Existing sessions running before
the agent hooks were installed do not have those hooks loaded. Restart only
the affected agent, not its enclosing Herdr session or server.
The phone and WezTerm both connect to the same live agent. Termnav is not
required on the phone. If a session is missing from the picker, check
`herdr session list --json` through a non-interactive SSH login using the
same user and host as Moshi. The picker inventories running sessions over
SSH. Seeing a session there does not prove its agent is reporting Chat View
events. For Herdr Core (`hc`), compare the Core entries in
`moshi-hook mux ls --json` instead. Core and native Herdr TUI session
inventories are not interchangeable.

## Extending Herdr

Start with stock Herdr configuration, a supported upstream API, or a maintained
integration that fits the workflow. Keep reusable policy in the tools that
already own it, such as Termnav for terminal routing. Consider a patch only
after testing the supported options and documenting why none fits. Keep such
patches narrow and track the upstream path that can retire them.

### Shell history

`Ctrl+R` in a focused Bash or Zsh pane runs Atuin in a Herdr popup. Tab
returns the selection for editing, Enter follows Atuin's `enter_accept`
setting, and Escape cancels. The popup is shared by clients viewing the same
Herdr session, while the result goes back only to the shell that opened it.
If Herdr cannot open the popup, the shell uses Atuin's inline search. The
first use links the maintained `dotfiles.atuin` plugin locally. To opt out,
disable that plugin in Herdr. This does not change Atuin in tmux.

### Visible pane IDs

Dot manages [Pane Identity](https://github.com/Ghost-LZW/pane-identity) through
Herdr's native plugin installer. Its exact Git commit is pinned in the
`herdr.sh` merge hook. Change that pin deliberately and test it with the
managed Herdr build. Routine updates never track the plugin's moving branch.
The plugin needs Python 3.11 or newer on the Herdr server.

The pane ID appears first in each border, including single-pane tabs by
default. It is a display title, so your manual names remain intact. Local
border preferences still take precedence, and another plugin's metadata
title can temporarily take precedence over the ID. Tabs keep their human
names. Use the host, named session, and full pane ID when directing an
agent, for example “read pane `w1:p3` in `nas:ds`.” A pane moved into
another workspace gets a new canonical ID.

On first installation, Dot reloads and refreshes existing local sessions.
An update with `DOTFILES_KEEP_SESSIONS=1` or from a release folder leaves the
plugin to the next one.
Later updates do not resume a paused plugin. To pause or resume it for a
session, use `herdr --session NAME plugin action invoke pane-identity.clear`
or `pane-identity.refresh` with the same command. Clear its displayed IDs
before disabling it in the registry. If a first reload was interrupted,
retry with `dot update -f` and use the session's `pane-identity.refresh`
action if needed. Check `herdr --session NAME plugin log list --plugin pane-identity`
for plugin errors.

### Automate exact panes

Use Herdr's own commands. Discover the intended named session with
`herdr session list` and resolve IDs with `herdr --session NAME pane list`
or `herdr --session NAME agent list`. Read a pane with
`herdr --session NAME pane read PANE --source recent`. For a shell, use
`pane send-text PANE TEXT` and send Enter separately with
`pane send-keys PANE Enter` only if submission is intended. For an agent,
prefer `agent prompt TARGET TEXT --wait --timeout 30000`. It observes agent
states, not turn IDs, so check that the agent is not already working if the
wait must correspond to a new submission. For a shell marker, use
`pane wait-output PANE --match MARKER --timeout 30000` with a fresh marker,
since it also checks retained output.

For tests that launch Herdr, use isolated XDG config, data, state, and
runtime directories. Set the test's own API and client socket paths, and
check them before stopping a server. An explicit `--session` derives its
socket from the config root, even if socket environment overrides are set.

## Update the pin or roll back

[herdr-build.lock](../../../../.config/shdeps/hooks.d/herdr-build.lock) owns the whole
pin. Its first line holds the version reported by `herdr --version` with a
leading `v`, the GitHub repository, and the exact release tag. Keep the full
`+` build label if the binary reports one. The other lines hold the
per-platform SHA-256 digests. Update them together. Shdeps checks both the
exact reported version and the bytes, so it can distinguish builds even if
`herdr --version` doesn't change. `shdeps list` shows the selected release tag.

Prefer the official `herdrdev/herdr` stable release once it includes the
needed fix. For a temporary backport, use a verified immutable release from
[Herdr Builds](https://github.com/cgraf78/herdr-builds) and take the reported
version, tag, and digests from its published `snapshot.lock`. Older snapshots
without `reported_version` report the base version. The current rebuild
preserves outer-terminal hyperlinks with mouse mode on and supports native
command copy. It does not carry the experimental tab handoff. To return to
stock or roll back, restore the previous version, source, tag, and checksums
in this same lock format. Run `dot test herdr-config`, full `dot test`, and an
isolated Shdeps update.
Let Shdeps replace the binary through `dot update`, not Herdr's updater.

To go back to tmux, use `ds --mux tmux` or unset your local `DOTFILES_MUX`
override. You do not need to stop Herdr or remove any installation or
session state. The adopted original remains available in `local.toml`.
