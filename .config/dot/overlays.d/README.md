# Dot Overlays

Overlays extend the always-active base dotfiles with optional capability,
private, machine-specific, or project-specific files. Each overlay is declared
by a config file in this directory. When `profiles.d/` exists, Dot reads only
descriptors selected by the resolved profile.

## Adding An Overlay

1. Create a conf file such as `50-myoverlay.conf`, choosing an unused prefix.
2. Track it in the base repo with `git add` from `$HOME`.
3. Run `dot update`.

When the overlay matches the current machine and its remote is reachable,
`dot update` clones it to `~/.dotfiles-<name>` and symlinks files from its
`home/` directory into `$HOME`.

For an existing checkout, `dot update` requires its recorded `origin` URL to
match the configured `url` exactly before pulling. The exact comparison keeps
local paths and SSH host aliases authoritative instead of guessing that two URL
spellings name the same repository. A mismatch is left untouched and reports an
explicit adoption command appropriate to the checkout's origin state; run that
command only after verifying that the checkout is the intended overlay. Missing
and ambiguous origins use `remote add` and `config --replace-all`, respectively.
Relative local URLs are resolved from `$HOME` before cloning and comparison, so
their identity does not depend on the directory where `dot update` is invoked.

Adding a file to an existing overlay is just normal Git work in that overlay:
add the file under `home/`, commit it, push it, and run `dot update`.

## Conf Format

```text
url=git@github.com:user/dotfiles-work.git
optional=true
platforms=linux
hosts=workbox1
```

- `sync` defaults to `git`; set it to `none` only for a filesystem-managed
  source as described below.
- `url` is required for Git overlays.
- `optional` is optional. Set it to `true` for private overlays that should be
  used when available but skipped when the current machine cannot clone or pull
  them. Leave it unset for required overlays; missing keys or clone failures are
  reported as update failures.
- `platforms` is optional. Values are `linux`, `macos`, `wsl`, and
  `android`. WSL reports only `wsl`, so `linux` does not match it; Termux
  matches both `linux` and `android`.
- `hosts` is optional and matches `hostname -s`, case-insensitively.

Use only the keys listed here until every host runs a Dot release that knows a
new one. Releases before cgraf78/dot#237 fail `dot update` on an unknown key;
later releases skip the overlay instead of activating it (lifecycle state
`selected-unsupported`).

Prefix a platform or host with `!` to exclude it. When both `platforms` and
`hosts` are present, both must match. A conf with no filters applies
everywhere.

## Names And Priority

The filename determines both the overlay name and the link order:

```text
20-nvim.conf     -> nvim     -> ~/.dotfiles-nvim
30-dev.conf      -> dev      -> ~/.dotfiles-dev
80-personal.conf -> personal -> ~/.dotfiles-personal
90-work.conf     -> work     -> ~/.dotfiles-work
```

Numeric prefixes sort alphabetically. When multiple overlays provide the same
file, the later overlay wins.

## Overlay Repo Layout

Only files under `home/` are linked into `$HOME`.

```text
my-overlay-repo/
├── home/
│   ├── .config/shell/env.d/80-myoverlay.sh
│   ├── .config/shell/interactive.d/80-aliases.sh
│   ├── .config/dot/merge-hooks.d/myapp/README.md
│   ├── .config/shdeps/hooks.d/mytool.sh
│   ├── .local/bin/my-script
│   └── .local/lib/dotfiles/merge-hooks.d/myapp.sh
└── README.md
```

Files outside `home/` stay inside the overlay repo.

Overlay `.config/shell/env.d/` fragments load in every shell, including
fill-only non-interactive ones that must keep caller values. Export overlay
defaults with `_shell_env_set NAME VALUE` rather than `export`, with the
plain-export fallback for older base checkouts; see
[Environment Ownership](../../shell/README.md#environment-ownership).

Create a new overlay repo with any repo name; the local clone destination is
derived from the conf filename.

```bash
mkdir -p ~/my-overlay-repo/home
git -C ~/my-overlay-repo init
# add files under home/
git -C ~/my-overlay-repo add -A
git -C ~/my-overlay-repo commit -m "initial"
# push to a remote, then create the conf in the base repo
```

No extra overlay-specific plugin point is needed. Symlinking into `$HOME` makes
overlay-provided files appear in the same directories that `dot update` already
scans, such as `merge-hooks.d`, `hooks.d`, shell config directories, and
`.local/bin`.

## Filesystem-Managed Sources

Use a machine-local `*.local.conf` descriptor when another tool or a manual
setup step already places the overlay source on disk. These descriptors live in
the normal `~/.config/dot/overlays.d/` directory and are ignored by the public
base repository:

```text
sync=none
path=~/projects/example-overlay
```

The source uses the same `home/` layout as a Git overlay. `dot update` links its
files and runs the normal merge, dependency, and cleanup lifecycle, but it does
not run Git, synchronize, configure, or otherwise manage the source repository.
The filesystem overlay is also omitted from `dot fetch`, `dot push`,
`dot status`, and `dot diff`.

`path` must be an absolute path or start with `~/`. It may contain spaces. A
`sync=none` descriptor cannot also set `url`, `optional`, or use a companion
`.ssh` file. Its `.local.conf` suffix is not part of the overlay name, so
`10-project.local.conf` names the overlay `project`.

An active filesystem source must have a readable, searchable `home/` directory
and readable file entries. Source symlinks must resolve to usable files or
directories. If validation fails, `dot update` stops before repository
synchronization or finalization; `dot init` validates after the base checkout
and before overlay pulls or finalization. Removing a source file
removes its managed link on the next successful update. Removing the descriptor
removes all of its managed links without needing the source tree to remain
available; user-replaced paths are preserved.

For a manual cutover from a Git overlay, replace its descriptors before running
`dot`:

1. Remove the Git `*.conf` descriptor and any companion `.ssh` file.
2. Place a same-name `*.local.conf` descriptor for the filesystem source. For
   example, replace `10-project.conf` with `10-project.local.conf`; both name
   the overlay `project`, so do not leave them present at the same time.
3. Run `dot update`, then `dot doctor` to verify the result.

That update directly repoints retained managed links to the filesystem source,
removes links for files that are no longer provided, and adds links for new
files. The previous Git checkout is left untouched but is no longer managed by
`dot`, so it can be removed separately after verification if desired.

To roll back, replace the local descriptor with the previous Git descriptor
and companion `.ssh` file before running `dot update`.

## Private Overlays

Use `optional=true` for private overlays that should not exist on every
machine. `dot update` and `dot init` try to clone or pull optional overlays
when the configured Git URL is accessible, but a failed clone or pull is treated
as "not available here" instead of failing the whole update. This is the right
shape for personal private overlays that should automatically appear on
machines where normal GitHub SSH authentication has access:

```text
url=git@github.com:user/dotfiles-personal.git
optional=true
```

Some private overlays also need a dedicated SSH deploy key for access control.
Those overlays can have a companion `.ssh` file next to the `.conf` file:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/<name>-deploy -C "<name> deploy key" -N ""
scp ~/.ssh/<name>-deploy <other-host>:~/.ssh/
```

Add the public key as a deploy key on the remote. Enable write access only on
machines that should push to that overlay.

```text
Host github-dotfiles-work
  HostName github.com
  User git
  IdentityFile ~/.ssh/dotfiles-work-deploy
  IdentitiesOnly yes
```

Point the conf URL at that host alias, with the user in the URL:

```text
url=git@github-dotfiles-work:user/dotfiles-work.git
optional=true
```

Keep the `git@`: tools that resolve a remote to its GitHub repository (such
as git-tools' `git pr-land`) read only the `user@host:owner/repo` form and
treat a bare `host:path` as a non-GitHub remote.

The dotfiles-owned `pre-sync.d/10-overlay-ssh.sh` extension merges only
companions for selected, eligible descriptors into `~/.ssh/config` before
repository synchronization. The companion must have the descriptor's exact
stem, including its numeric prefix. The phase-one prepare pass preserves
unmentioned managed aliases; the final reconcile pass removes aliases that are
not in the validated final eligible set. Standalone `dot` provides this selected
record set and lifecycle stage but never interprets SSH syntax. Machines
without the key skip an optional overlay until the key is installed.

## Removal

When an overlay conf is deleted or its filters stop matching the current
machine, `dot update` removes that overlay's symlinks and restores any shadowed
base-repo files.
