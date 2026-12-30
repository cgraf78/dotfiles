# Base Merge-Hook Inputs

This directory contains declarative input for the merge hooks owned by the
always-active `dotfiles` repository. Executable hooks live under
`~/.local/lib/dotfiles/merge-hooks.d/`.

Base owns agent-rule aggregation, cron, global ignore policy, SSH, tmux,
WezTerm, Herdr, macOS Terminal, iTerm2, and Karabiner integration. Some
instance directories here
(`ssh/`, `tmux/`, `wezterm/`) hold only a README. Two base hooks have no
directory in this tree at all: `sshd.sh` installs Termnav's system sshd
`AcceptEnv` fragment when `dot update` runs as root, and `grok-rc.sh` strips
the block Grok's installer appends to the tracked `~/.zshrc` and `~/.bashrc`.
Editor and development applications contribute their own same-named input
directories from `dotfiles-nvim` and `dotfiles-dev`; their documentation lives
in those repositories.

Ordered source families use direct files and `<name>.replace/` groups. Direct
files aggregate in lexical order. A replace group contributes only its last
lexical file, and that winner is sorted back into the family by relative path.
Numeric prefixes belong inside a family, not on the top-level hook name.

The standalone Dot runtime discovers executable hooks in lexical order and
runs independent hooks in isolated workers. `cron.sh` replaces the user
crontab as one unit, but no other hook touches it, so it runs in the parallel
batch. Failed hooks do
not suppress later hooks, but they make the aggregate update fail.

Keep reusable mechanics in Dot's public hook API and target-specific policy in
the owning overlay. Base inputs and hook instances currently cover:

- agent-rule manifests through `agent-rules-sync`;
- filtered cron entries and their PATH;
- global ignore patterns;
- terminal and keyboard application policy;
- SSH fragments, including selected-overlay transport fragments prepared by
  the pre-sync hook;
- per-account GitHub transport policy (SSH or token-authenticated HTTPS),
  documented in [`github-transport/README.md`](github-transport/README.md);
- [Herdr configuration](../../../.local/share/doc/dotfiles/herdr.md) based on the installed
  Termnav key profile;
- the tmux reload and the WSL-only copy of the WezTerm config into the
  Windows home, declared by README-only instance directories.

With `DOTFILES_KEEP_SESSIONS=1`, the tmux and Herdr hooks install the new
config while deferring live reloads and Core activation. Use it to update a
machine where long jobs run in such sessions. The next update without it reloads tmux,
and that includes the scheduled one, where cron runs it. Herdr sessions reload
with `dot update -f`, or with the next change of their config. Core activation
uses a graceful restart for a newer verified Core release or a selected
channel switch at the same or newer upstream base, including during a
scheduled update.

Use native source formats where practical. Never place credentials, private
hostnames, or machine-local selectors in this public tree.

Terminal settings shared by WezTerm, macOS Terminal, and iTerm2 live in
[`../../terminal/settings.json`](../../terminal/settings.json) rather than in three
application exports. Start at [the WezTerm editing map](../../wezterm/README.md)
or [the shared-settings guide](../../terminal/README.md) before changing these
profiles. The `terminal` and `iterm2` hooks generate and select native Dotfiles
profiles; the WSL `wezterm` hook publishes the companion data before the config.
