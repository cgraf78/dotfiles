# macOS Terminal profile

The `terminal` merge hook runs during `dot update` on macOS after Shdeps installs
the Nerd Font. It creates the managed **Dotfiles** profile and, when it adds it,
sets both `Default Window Settings` and `Startup Window Settings` to it. After
that your choice stays.
Existing profiles and unrelated application preferences remain unchanged.
On a fresh account, Apple's bundled profiles are retained alongside Dotfiles.

`~/.config/terminal/settings.json` supplies the font, macOS font size, initial
dimensions, spacing, cursor, scrollback, terminal type, and Night Owl (Gogh)
colors shared with WezTerm and iTerm2. The palette
matches [WezTerm's built-in scheme](https://github.com/wezterm/wezterm/blob/main/config/src/scheme_data.rs).
The font's family and weight select the WezTerm face; its PostScript name selects
the same face in Terminal. Keep these fields aligned when changing fonts.
`profile.json` here owns Terminal-specific settings such as font antialiasing. Local changes to the managed profile are
replaced on the next update; customize another profile for unmanaged settings.

Preferences are read and written through `defaults`, including readback
verification. Repeated updates do not rewrite matching settings. The profile
is installed before either default selector is changed, and a detected edit
between the initial read and publication aborts the merge. Terminal can still
edit preferences concurrently after that check; avoid editing profiles during
an update.

A running Terminal may retain its old font and theme until a new window is
opened or Terminal is quit and reopened; the hook never closes sessions.
Terminal's native title bar, rendering, padding, and effects differ from
WezTerm, so the profile matches the supported appearance settings.

The implementation is `~/.local/lib/dotfiles/merge-hooks.d/terminal.sh`.
