# Karabiner Merge Hook

This directory declares the `karabiner` merge-hook instance. Its declarative
source is the ordered `profiles.d/` family in this directory. Each JSON file
uses the native Karabiner top-level shape with a `profiles` array.

An update replaces the content of a profile declared here, but not which
profile is selected: pick another one in Karabiner and it stays. A declared
profile's own `selected` value applies only when the profile is first added.

The executable hook implementation lives at
`~/.local/lib/dotfiles/merge-hooks.d/karabiner.sh`.

Treat terminal clients such as WezTerm, Ghostty, Sheprd
(`so.pen.herdr-gpui`), and the Ovis desktop app (`sh.ovis.desktop`) alike in
the Windows profile's app conditions. Normal terminal chords like Ctrl+B
must reach the client unchanged, while Ctrl+Shift+C keeps the terminal-only
copy mapping. When adding a terminal client, check the positive app
conditions as well as the exclusions.

The Cmd+number rules for the Dock accept any extra modifier. A rule for
Shift+Cmd+3/4/5 must therefore stand above them, or the screenshot keys of macOS
open an app instead.

WezTerm owns Ctrl+V in its own keymap. Sheprd and Ovis instead use native
macOS paste in both their chat and terminal surfaces. Map Ctrl+V and
Ctrl+Shift+V to Cmd+V only in those two apps. This also avoids Sheprd's
image-only handling of a plain Ctrl+V in the terminal.

Do not remap plain Ctrl+C app-wide. Karabiner can identify these apps but
cannot tell a terminal from a chat editor, and replacing Ctrl+C would
also replace terminal interrupt. Use Ctrl+Shift+C (or Cmd+C) for native
copy in chat. Ovis handles plain Ctrl+C in its terminal itself: it copies a
selection if there is one and otherwise sends interrupt.

In native Ovis, enable **Settings → Shortcuts → Use herdr's prefix keys**.
It reads the Mac's Herdr config even when you open a NAS pane. Focus the
terminal to use Ctrl+B then `"` or `%`. Ovis doesn't import unprefixed
Herdr commands like the Termnav Ctrl+H/J/K/L bindings. Those keys remain
available to the program running in the pane. Ovis's own shortcuts
(Cmd+Shift+Up/Down by default) select the previous or next pane, not a
spatial neighbor. Use the Herdr TUI for directional navigation across
Neovim windows and panes.

Karabiner uses the first rule that matches a key. `Space (Ctrl) [Only VS Code]`
stands above the general Ctrl+Space rule and leaves the key alone in VS Code,
where it opens suggestions. Ctrl+Shift+Space there, and Ctrl+Space in other
apps, still go through the general rule.

The cross-layer policy for macOS physical remapping, VS Code context routing,
and the reserved F16-F20 transport range is documented in the
[`dotfiles-dev` VS Code keybinding guide](https://github.com/cgraf78/dotfiles-dev/blob/main/home/.config/dot/merge-hooks.d/vscode/keybindings/README.md#macos-physical-key-ownership).
The repository link remains usable when the development overlay is not selected
on the local machine.
