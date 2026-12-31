# Base Shdeps Hooks

Hooks in this directory implement base-specific dependency behavior that cannot
be expressed by a normal Shdeps declaration. A hook may define `exists`,
`version`, `install`, `post`, or `uninstall` according to the Shdeps API.

Keep hooks idempotent and portable across Linux, macOS, WSL, and Android. A
managed install must verify downloaded content before publication, replace its
payload atomically, and never overwrite a user-owned public command.

`SHDEPS_RELEASE_DIR` names a local folder with releases that replaces GitHub on
machines without internet access. The tmux and Herdr hooks read their
pinned build from it, at `<owner>/<repo>/<tag>/<asset>`. The hc-tui hook
selects the latest full cgraf78/hc-tui-builds release through Shdeps'
native installer, from `cgraf78/hc-tui-builds/releases.json` offline.
Core selects the followcat GitHub release through Shdeps on Linux x86-64 and the official
`herdrdev/herdr-core/latest.json` manifest and matching archive on other
supported platforms. The hooks verify the supplied release as they verify a
download and leave a working installation in place if its replacement is omitted.

The base repository owns hooks for Dot, terminal/navigation tools, fonts,
clipboard support, shell support, and the pinned tmux build. Neovim hooks belong
to `dotfiles-nvim`; development-language and formatter hooks belong to
`dotfiles-dev`.
