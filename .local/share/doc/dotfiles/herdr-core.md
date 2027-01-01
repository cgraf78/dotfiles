# Herdr Core and hc-tui

The managed Core server and followcat hc-tui are available alongside Herdr
and tmux. On supported non-root Linux, WSL and macOS accounts, `dot update`
installs the managed `hc` and `hc-tui` commands without starting a server.
Core follows the latest release in its platform's selected channel.
The same managed Core executable is also available as `herdr-core`, which
native Core-to-Core SSH connections discover on the remote host.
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

The official Herdr desktop app attaches to a local Core and can add a
remote named Core session over SSH. From an outer shell on the desktop
host, discover the intended remote session and add it to the app's Core:

```bash
ds --mux hc -l nas
hc machine add nas --session lab
```

Use the session name from the inventory. `hc machine add` defaults to the
remote Core's `default` session if no name is supplied. Its SSH probe looks
for `herdr-core` in PATH or `~/.local/bin/herdr-core`; run `dot update` on
the destination if the managed alias is missing. The Core connection uses
SSH, and the Ovis HTTPS site is a separate web frontend.

## Detach, stop, and update a session

Ctrl+B then `d` or `q` detaches the TUI and leaves the Core and its programs
running. Exiting the final terminal normally creates a replacement workspace.
In hc-tui 0.1.59, repeatedly exiting a newly created shell within two seconds
can trigger the client's startup-loop guard and leave an empty view. Ctrl+B
then Shift+N creates a new workspace from that view.

To stop the named Core session, detach and run the following from an outer
shell:

```bash
ds --mux hc -k --target lab
ds --mux hc -l
```

For a remote session, use `ds --mux hc -k nas:lab` and check
`ds --mux hc -l nas`. When the name disappears from the running-session
inventory, the Core server has stopped. A subsequent explicit attach starts
it with the installed Core binary. Stopping ends its active programs and
retains persisted session state for reuse. A frontend that reconnects with
`hc connect` can start the stopped Core again. Stop that reconnecting
frontend first when planning downtime.

On a Mac where Santa decides which programs may start, an update asks Santa
before it starts a new build. A refused one waits beside the installed one,
which stays in use. Each update then names the version and its SHA-256.

To approve it, run `dot update` in a terminal. It starts the refused build once,
so that Santa shows its window, which names the program: `hc-tui`, or
`herdr-core` for `hc`. Approve it there and run `dot update` again. An update
from cron, with `--cron` or `--quiet`, or without a terminal never opens that
window.

`dot update` activates newer verified releases of both Core and the managed
hc-tui. Terminal holders keep programs alive during a Core server handoff.
Managed hc-tui clients wait for an idle input and layout state, then use their
native graceful restart to reconnect to Core inside the same outer terminal.
An older hc-tui client needs one detach and reattach to acquire this feature.
Client-local focus and other transient UI state may reset to the normal
startup view. For `ds nas` over ET or SSH to NAS followed by `ds`, both
programs run on NAS. For `hc-tui --remote`, update the client on the machine
where it runs and Core on the machine hosting the session. Probe installed
versions using `hc-tui --version` and `hc --version`.

From a live Core terminal, the running server version can be checked with
`HC_SOCKET="$HC_TERMINAL_SOCKET" hc server status --json` (the `version`
field). Core also supports `hc server restart` for a planned restart with
running programs retained. Discover the active session and explicitly select
its socket before sending that request.

## Operate terminals and agents

Read `hc --skill` for the manual that matches the installed binary, followed
by `hc-tui --skill` when arranging terminals in the TUI. Use the current
command help for exact arguments and the user's existing rules for approvals,
delegation and worktree ownership.

Core sessions have their own terminal IDs such as `t1` and `t2`. They are
distinct from native Herdr pane IDs, including the IDs shown by the Pane
Identity plugin. IDs can be reused on different Core servers. In the immediate
Core terminal (`TERM_PROGRAM=ghostty`, a nonempty `HC_TERMINAL_ID` and an
absolute, user-owned `HC_TERMINAL_SOCKET` Unix socket), the native identity
takes precedence over inherited `TMUX`, `TMUX_PANE` or `HERDR_*` variables.
A nested terminal or unrelated shell can inherit those values too. From an
actual Core terminal, select its own socket explicitly before addressing a
terminal on that server:

```bash
HC_SOCKET="$HC_TERMINAL_SOCKET" hc get --json "$HC_TERMINAL_ID"
HC_SOCKET="$HC_TERMINAL_SOCKET" hc ls --json
```

From outside Core, discover live sessions first: `ds --mux hc -l` (or
`ds --mux hc -l HOST` for a remote host). `hc ls`, `hc server status` and
`hc schema` can start a stopped Core, so avoid using them to search for
servers. Select the intended running server with its exact `HC_SOCKET`
or `HC_SESSION`.
For a different session selected by name, use a subshell to avoid inherited
socket and parent identifiers from the source terminal:

```bash
(
  unset HC_SOCKET HC_TERMINAL_SOCKET HC_TERMINAL_ID
  export HC_SESSION=lab
  hc ls --json
  hc get t1
  hc read t1 --lines 80
  hc send t1 'run the test suite'
  hc wait t1
)
```

Use the actual ID returned by the inventory, including the machine prefix
for a terminal on an added Core machine. `hc send` pastes text and submits
it. Use `hc keys` for individual keys, or `hc interrupt` to interrupt a turn.
Use `hc wait` or `hc send --wait` for agent turns, and read the terminal
before retrying uncertain delivery. Programs without native OSC 7501 agent
reports may have no status. A blocked state or visible approval prompt needs
the user's decision; do not override it with forced delivery. Stop or remove
only the exact temporary terminals you own when their work is finished.
Stopping or restarting a Core server affects its whole session.

For authorized agent launches, use `hc run --bg` with a task, the intended
cwd and a template or interactive agent command. The new terminal is normally
a child of the calling Core terminal; use `--outlive-parent` only when the
user wants an independently persistent terminal. For a new tab or split in
the same workspace, read the caller's exact `herdr.space` and `herdr.tab`
labels and follow `hc-tui --skill` for placement. Preserve opaque workspace
IDs verbatim. Check the returned terminal ID and the `first_message.sent`
result when a launch includes an initial task. Avoid writing client layout
documents or broadcasting a focus request to every viewer just to inspect
or interact with an agent.

## Configuration and interaction

Core owns its native settings under `~/.config/herdr-core/` (or the
equivalent XDG path). The managed hc-tui launcher always gives its client
the independent `~/.config/hc-tui/config.toml` file. It uses the XDG
configuration root if set and leaves an inherited legacy Herdr config
out of its routing. Keep that file and its containing directory independent
of the legacy configuration. The launcher refuses a symlinked or hard-linked
legacy configuration.

Dot initializes this separate client config from the Core profile shipped
with Termnav when that asset becomes available. The compatible 0.1.59
profile refresh also migrates an exact, unmodified initial profile from the
original Termnav asset. Customized profiles, including changes made from
the hc-tui Settings interface, retain user-owned settings outside the
managed preferences below. Merge wanted bindings from
`termnav asset-path examples/hc-tui.toml` when customizing the profile.
If the profile is absent the client uses its built-in defaults until the
next update, or until Settings creates its own configuration. The new
profile requires hc-tui 0.1.59 or later, so offline updates that retain an
older client defer the profile refresh.

With hc-tui 0.1.66 or later, Dot also enables agent status icons in tab
titles, agent labels in pane borders, a collapsible idle-agent group, and
the compact sidebar with search, letter workspace marks, and a five-column
folded rail. Ctrl+B then `f` turns the focused split between side-by-side
and stacked panes without restarting their terminals. An exact stock
profile receives this contribution on upgrade and drops it if the installed
compatible client rolls back below 0.1.66. Customized profiles retain
user-owned presentation and bindings. The split
shortcut changes hc-tui's own layout; it does not synchronize the desktop
Herdr.app split tree.

Dot manages Core's `history_mb = 16` and three hc-tui preferences,
including on customized profiles: `ui.prompt_new_tab_name = false`,
`advanced.attach_history_lines = 10000`, and
`advanced.scrollback_limit_bytes = 20000000`. The hook seeds new managed
configurations and updates these fields in existing TOML, preserving other
settings and comments. Customized configurations need Python 3.11+ for the
validated in-place edit; the development overlay provides it. A base-only
host lacking the parser keeps its customized file and reports the deferred
merge. Stock profiles can converge without Python.

The Core budget applies to new or restored terminal screens. Reloading
hc-tui's config with Ctrl+B then Shift+R applies the tab prompt behavior
and the advanced settings for subsequent cold attachments and VT creations.
No service restart is required to install these preferences.

With the managed navigation build of hc-tui and the matching Termnav
release installed, Dot also adds the separate
`termnav asset-path examples/hc-tui-navigation.toml` snippet to stock
profiles. Ctrl+H/J/K/L navigate directly in the attached Core client.
From Neovim, the shortcut first moves between editor splits, then moves
to the adjacent Core pane at a split boundary. The command consults the
focused terminal on its own machine, including remote attachments, and
each client owns its own pane focus. Prefix then H/J/K/L also remains
available as native focus control. For customized configuration, merge
the navigation snippet into the existing TOML in the desired location.
Detach and reattach the client to load new bindings. The terminal's host
also needs the matching Termnav release and newly started Neovim instances
load its split-navigation callback.

The profile provides a Ctrl+B prefix, native directional focus, native
tab and agent controls, native notification delivery, and scratch shell and
lazygit popups. With the matching Termnav release, WezTerm's Ctrl+Tab and
Alt+brace gestures reach the opted-in Core client while it is attached.
Core shell prompts emit OSC 133 prompt boundaries when the shell has a native Core
terminal identity and owned socket. Atuin uses its normal inline search.
The native Herdr popup integration and long-command notifications are
legacy-specific, so the Core setup currently uses its own popup controls
and agent status indicators.

With the refreshed hc-tui profile, terminal IDs appear on pane borders and
single-pane tabs. Prefix then Ctrl+A opens the native terminal navigator;
prefix then `i` opens an identity popup with the focused terminal ID,
actual hostname, session environment and exact Core socket. The native
hostname status item appears when Core supports that capability; Core
0.1.23 lacks it, and hc-tui does not currently render a dynamic host/session
status command. The popup provides the exact identity on remote attachments
as well. Both tmux-style split keys (`%` and `"`) and native (`v` and `-`)
split aliases are available after the prefix.

Live Ctrl-click links work for labeled HTTPS hyperlinks and soft-wrapped
raw URLs in hc-tui. On reattachment, Core's replay does not preserve OSC 8
and OSC 133 metadata. A previously labeled link can become inactive, and a
raw URL that wraps across rows can open only its first-row fragment.
Historical command boundaries are likewise unavailable after that replay.

## Versions and updates

The client floats to the latest full
[hc-tui Builds](https://github.com/cgraf78/hc-tui-builds) release. Shdeps'
native GitHub release installer selects and checks the archive, requiring
a published checksum (`release-required-checksum-v1`), and Dotfiles
publishes the verified executable at the existing managed client path
with a local receipt naming its exact version and digest. There is no
tracked client version pin: publishing a release is the rollout, and the
next `dot update` installs it. A command or payload directory owned
outside Shdeps is preserved, and a newer installed client is never
downgraded by an older release folder. Prefer an official release once
upstream provides equivalent directional navigation and package-managed
live restart.

Core temporarily follows [our Followcat fork release](https://github.com/cgraf78/herdr-core/releases)
on Linux x86-64 (including WSL) through the `followcat-local` channel. It
includes [the proposed SemVer compatibility fix](https://github.com/followcat/herdr-core/pull/6)
with a distinct `+followcat.N.local` build marker so Ovis accepts the stable
Core base version. Native Core on macOS and Linux ARM64 follows the
official release manifest. Shdeps selects and checks the fork's GitHub release
archive using its normal release installer. The official adapter uses the
publisher's manifest and verifies the selected archive digest. Both publish
the executable atomically at the existing managed Core path and record its
verified version and executable digest locally. The fork install requires
Shdeps' `release-required-checksum-v1` capability, which rejects releases
without a checksum for the selected asset. There is no tracked Core version pin.

Use `dot update` for both tools. The client suppresses its own version check
and rejects `--upgrade`; `hc update` can change the managed executable outside
Shdeps. After Shdeps installs the selected Core, the Dotfiles merge hook
applies the same release comparison used by the installer to verified
running local sessions. Its private helper uses Core's native restart
protocol and verifies the session identity, process executable and
replacement binary digest. This works independently of any DS client.
A deliberate selected-channel switch can use the same or a newer upstream
base, and fork revisions are compared numerically. A deliberate switch
between the local and upstream fork can use the same fork revision when the
metadata marker differs. Equal full versions, stopped sessions and
independently installed instances are skipped.
After client configuration convergence, Dot publishes a hard link to the
verified hc-tui executable in its managed payload directory. The launcher
opts clients into checking that approval every ten seconds. A strictly newer
patched version can activate once the client is idle, and equal versions,
older versions, unapproved or deferred installs and unmanaged clients are
skipped. This works on supported Linux, WSL and macOS installations.
Scheduled updates follow the same policy. Set `DOTFILES_KEEP_SESSIONS=1` to
defer both activations; the next ordinary update can activate the releases.
Existing terminal holders retain their original executable until their
terminals exit. The Core server itself runs the new version immediately
after a successful handoff.

To return to [Followcat's upstream fork](https://github.com/followcat/herdr-core/releases)
once its compatible release is available, use
`DOTFILES_HC_CHANNEL=followcat dot update`. To select official Core on a Linux
x86-64 host, use `DOTFILES_HC_CHANNEL=official dot update`. Set the corresponding
environment value in the host's shell configuration to persist the
selection through scheduled updates. To restore the fleet-wide upstream
fork default, change the Linux x86-64 default in `_hc_core_channel` to
`followcat`. A lower upstream base or fork revision, or a return to the
prerelease spelling at the same upstream base, is deferred to preserve
the installed release.

For an offline update, the GitHub-release channels use the normal Shdeps
release folder (`cgraf78/herdr-core/releases.json`,
`followcat/herdr-core/releases.json` and
`cgraf78/hc-tui-builds/releases.json`, with archive and checksum assets).
The official Core uses `herdrdev/herdr-core/latest.json` and its matching
`herdrdev/herdr-core/<version>/<asset>` within `SHDEPS_RELEASE_DIR`.
A managed installed program remains usable when its release is omitted
from the folder. Check installation and the independent configuration with
`dot doctor`.

To roll back the client, publish a newer hc-tui-builds revision carrying
the older recipe; the next `dot update` floats to it. Dot removes the exact navigation snippet from an otherwise
stock config when the installed client reports an official version and the
matching Termnav snippet is still installed. For a customized config or a
rollback without that Termnav asset, remove the navigate bindings from the
file before attaching with the official client. An older client also needs
the profile matching its supported settings.
