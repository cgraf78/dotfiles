# Herdr Core and hc-tui

The managed Core server and followcat hc-tui are available alongside Herdr
and tmux. On supported non-root Linux, WSL and macOS accounts, `dot update`
installs the pinned `hc` and `hc-tui` commands without starting a server.
Existing multiplexer defaults, services and sessions remain in use.

Use a separate name for your Core session:

```bash
hc-tui --session lab
HC_SESSION=lab hc ls --json
```

With the Core-capable release of `ds`, opt in explicitly:

```bash
ds --mux hc :lab
ds --mux hc -c hc-remote nas:lab
```

To attach to Core on a remote host over SSH, use `hc-tui --session lab
--remote nas` after the commands have been installed there. The local client
and remote server must use compatible versions. Core resolves the socket
for the named session by default. Where a deployment supplies an explicit
socket, use the exact `HC_SOCKET` for that server in each command.
A Core terminal gets `HC_TERMINAL_ID` and `HC_TERMINAL_SOCKET` from the
runtime. Keep those native identifiers with their correct server.

Core sessions have their own terminal IDs such as `t1` and `t2`. They are
distinct from native Herdr pane IDs, including the IDs shown by the Pane
Identity plugin. List terminals from the intended Core session before
targeting one. For example:

```bash
export HC_SESSION=lab
hc ls --json
hc get t1
hc read t1 --lines 80
hc send t1 'run the test suite'
hc keys t1 ctrl+c
hc wait t1
```

`hc send` pastes text and submits it. Use `hc keys` for individual keys or
interrupts. The `hc wait` command follows the program's state so a caller
can wait for work to finish. Any exported session selection applies to the
current shell. Use an explicit per-command `HC_SESSION=lab` when working
with more than one Core server. Core also has a native `hc server status`
and `hc server stop`; specify the desired session for either operation.

## Configuration and interaction

Core owns its native settings under `~/.config/herdr-core/` (or the
equivalent XDG path). The managed hc-tui launcher always gives its client
the independent `~/.config/hc-tui/config.toml` file. It uses the XDG
configuration root if set and leaves an inherited legacy Herdr config
out of its routing. Keep that file and its containing directory independent
of the legacy configuration. The launcher refuses a symlinked or hard-linked
legacy configuration.

Dot initializes this separate client config from the Core profile shipped
with Termnav when that asset becomes available. It leaves an existing
file, including changes made from the hc-tui Settings interface, intact.
If the profile is absent the client uses its built-in defaults until the
next update, or until Settings creates its own configuration.

The profile provides a Ctrl+B prefix, native directional focus, native
tab and agent controls, native notification delivery, and scratch shell and
lazygit popups. With the matching Termnav release, WezTerm's Ctrl+Tab and
Alt+brace gestures reach the opted-in Core client while it is attached.
Core shell
prompts emit OSC 133 prompt boundaries when the shell has a native Core
terminal identity and owned socket. Atuin uses its normal inline search.
The native Herdr popup integration and long-command notifications are
legacy-specific, so the Core setup currently uses its own popup controls
and agent status indicators.

Live Ctrl-click links work for labeled HTTPS hyperlinks and soft-wrapped
raw URLs in hc-tui. On reattachment, Core's replay does not preserve OSC 8
and OSC 133 metadata. A previously labeled link can become inactive, and a
raw URL that wraps across rows can open only its first-row fragment.
Historical command boundaries are likewise unavailable after that replay.

## Versions and updates

Both release pins are in
[hc-stack-build.lock](../../../../.config/shdeps/hooks.d/hc-stack-build.lock).
Each row records the SHA-256 of the upstream archive and the executable
inside it. Shdeps checks both digests and the program's reported version
before installing the executable. A command or payload directory owned
outside Shdeps is preserved.

Use `dot update` to install or refresh the pins. The client suppresses
its own version check and rejects `--upgrade`. Use the managed update
path for Core too, since `hc update` can change the installed executable.
Shdeps replaces the installed binaries without restarting a running
server. A running Core server can be restarted deliberately when its
session is ready for the new version.

For an offline update, the Shdeps release folder uses
`herdrdev/herdr-core/<version>/<asset>` and
`followcat/hc-tui/v<version>/<asset>` within `SHDEPS_RELEASE_DIR`.
A managed installed program remains usable when its archive is omitted
from the folder. Check installation and the independent configuration with
`dot doctor`.
