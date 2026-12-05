# Karabiner Merge Hook

This directory declares the `karabiner` merge-hook instance. Its declarative
source is the ordered `profiles.d/` family in this directory. Each JSON file
uses the native Karabiner top-level shape with a `profiles` array.

The executable hook implementation lives at
`~/.local/lib/dotfiles/merge-hooks.d/karabiner.sh`.

Treat terminal clients such as WezTerm, Ghostty, and Sheprd
(`so.pen.herdr-gpui`) alike in the Windows profile's app conditions. Normal
terminal chords like Ctrl+B must reach the client unchanged, while
Ctrl+Shift+C keeps the terminal-only copy mapping. When adding a terminal
client, check the positive app conditions as well as the exclusions.

Sheprd is a special case for paste. WezTerm owns Ctrl+V in its own keymap,
but Sheprd's Mac chat composer expects Cmd+V. Its remote terminal uses a
separate image-only path for plain Ctrl+V and may send the key to the
terminal instead of pasting text. Map Ctrl+V and Ctrl+Shift+V to Cmd+V only
in Sheprd to use its normal clipboard action in both surfaces.

Do not remap plain Ctrl+C app-wide. Karabiner can identify Sheprd but cannot
tell its terminal from a chat editor, and replacing Ctrl+C would also
replace terminal interrupt. Ctrl+Shift+C (or Cmd+C) is the copy shortcut
for the composer. Sheprd's transcript can also accept plain Ctrl+C when
the selection has focus.

The cross-layer policy for macOS physical remapping, VS Code context routing,
and the reserved F16-F20 transport range is documented in the
[`dotfiles-dev` VS Code keybinding guide](https://github.com/cgraf78/dotfiles-dev/blob/main/home/.config/dot/merge-hooks.d/vscode/keybindings/README.md#macos-physical-key-ownership).
The repository link remains usable when the development overlay is not selected
on the local machine.
