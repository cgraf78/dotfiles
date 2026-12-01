# Herdr TUI alongside tmux

Dotfiles installs Herdr on supported hosts, but tmux remains the default.
Nothing starts a Herdr server until you choose to use it. Automatic tmux
attach on SSH login, the existing ET path, and the terminal you use are
unchanged. Agents run under your normal user account on the destination host.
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

### Keep or adopt an existing config

`dot update` leaves existing unmanaged files and symlinks untouched. To adopt
an existing regular config deliberately, first back it up outside the generated
path, then move the original into `local.toml` beside it:

```sh
config_root="${XDG_CONFIG_HOME:-$HOME/.config}/herdr"
cp -p "$config_root/config.toml" "$config_root/config.before-dotfiles.toml"
mv "$config_root/config.toml" "$config_root/local.toml"
dot update
```

Do not run this migration over an existing `local.toml` or backup. Combine or
back up those files separately first. Without local settings the generated
profile disables first-run onboarding. Put local theme and other settings in
`local.toml`; don't edit generated `config.toml`. The Termnav profile owns the
`[keys]` table. If your settings define a conflicting table or key, `dot`
rejects the candidate without printing local settings into the update log.
Check `local.toml` privately with
`HERDR_CONFIG_PATH="$config_root/local.toml" herdr config check` and look for
overlap with the key profile. Either remove that overlap in your local copy or
keep your config unmanaged and merge the key profile by hand. No invalid
candidate replaces an existing managed config.

## Attach and switch projects

Use `ds --mux herdr` for the local session named `ds` or `ds --mux herdr NAME`
for another name. Set `DOTFILES_MUX=herdr` to select Herdr for local `ds`
launches in your shell. Dotfiles defaults to `DOTFILES_MUX=tmux` when no
preference is set, and an explicit `--mux` wins. For a remote Herdr session,
use `ds --mux herdr NAME @HOST -c ssh`.

Open a plain SSH login with `sshn HOST`, or disable automatic tmux for a normal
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
the released Termnav editor adapter is loaded. Use WezTerm's own tab controls
separately. Automatic tab handoff to WezTerm and nested multiplexers aren't
supported by this integration.

Detach with `Ctrl+B` then `d` in the managed profile, or `Ctrl+B` then `q` in
stock Herdr. Detaching leaves agents and shells running. `herdr --session
NAME server stop` is different. It ends processes in that named session, so
use it only when you're done with them.

On a Moshi-connected host with hooks installed, launch the agent directly in a
Herdr pane. Reconnect to the same host in Moshi, choose the named session in its
Herdr picker, then open that pane's Chat View. Existing sessions running before
the agent hooks were installed must be restarted to report Chat View events.
The phone and WezTerm both connect to the same live agent. Termnav is not
required on the phone.

## Update the pin or roll back

The first line of [herdr-build.lock](../.config/shdeps/hooks.d/herdr-build.lock)
is the sole Herdr release pin. To bump it, read the upstream GitHub release and
update the tag and all supported assets' SHA-256 digests together. Run
`dot test herdr-config`, full `dot test`, and validate the resulting
profile with the new Herdr binary on a supported test host before rollout.
Let Shdeps update the binary rather than using Herdr's standalone updater.

To go back to tmux, use `ds --mux tmux` or unset your local `DOTFILES_MUX`
override. You do not need to stop Herdr or remove any installation or
session state. To restore an unmanaged config backup, replace the managed
config with the backup. Subsequent updates preserve the unmanaged file.
