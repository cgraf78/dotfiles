# dotfiles

![Tests](https://github.com/cgraf78/dotfiles/actions/workflows/test.yml/badge.svg)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Bash Version](https://img.shields.io/badge/bash-%3E%3D4.0-blue.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20macOS%20%7C%20WSL-lightgrey.svg)](#)

Base dotfiles use `~/.dotfiles` as a separate Git directory with `$HOME` as the
worktree, plus profile-selected Git or filesystem overlays for additional
capabilities and environment-specific files.

- Fresh `dot init` clients set `core.bare=false` and an explicit absolute
  `core.worktree=$HOME` in `~/.dotfiles`. Existing legacy bare clients remain
  supported.
- `~/.dotfiles-<name>` repos are Git overlays discovered from
  `~/.config/dot/overlays.d/*.conf`; `sync=none` descriptors can point at
  sources managed outside dot.
- Overlay files live under each overlay's `home/` directory and are symlinked
  into `$HOME` by `dot update`.
- `base` is the smallest profile. `editor` includes `base` plus the public Nvim
  overlay; `dev` includes `editor` plus the public development overlay and the
  optional private work overlay. The optional personal overlay is part of
  `base`. This repository's root-global selector makes `editor` the default when
  no more-specific selector matches.
- `~/.local/lib/dotfiles` is the dotfiles client's executable policy runtime.
  The standalone Dot checkout and its public API remain separate.

macOS requires Bash 4+ (`brew install bash`). The system Bash 3.2 is too old.

## Quick Start

Personal machine:

```bash
curl -fsSL cgraf78.github.io/d | bash
source ~/.bashrc  # or: source ~/.zshrc
```

Machine with a private overlay using normal GitHub SSH access:

```bash
# Bootstrap the base repo and any matching overlays that your SSH key can read.
curl -fsSL cgraf78.github.io/d | bash
source ~/.bashrc  # or: source ~/.zshrc
```

Machine with a private overlay that uses a dedicated deploy key:

```bash
# Copy the overlay deploy key from a machine that already has it.
scp <source>:~/.ssh/<deploy-key> ~/.ssh/
chmod 600 ~/.ssh/<deploy-key>

curl -fsSL cgraf78.github.io/d | bash
source ~/.bashrc  # or: source ~/.zshrc
```

The public shortcut delegates to standalone Dot and selects this client
repository. `dot init` owns repository initialization, conflict backup, overlay
convergence, and extension execution. It backs up conflicting files under
`~/.dot-backup/` and installs the auto-update cron.

The shortcut clones this public repository anonymously over HTTPS, so a host
needs no GitHub SSH key to bootstrap. On a host that pushes to it, switch the
remote afterwards:

```bash
git --git-dir="$HOME/.dotfiles" remote set-url origin git@github.com:cgraf78/dotfiles.git
```

## Recovery

Scheduled updates call `dot` directly. Shdeps stages release archives before
replacing a working install and rolls back recoverable activation failures.
If the command is independently removed, run `shdeps update` manually to repair
the dependency. A hard interruption during the directory switch can require
restoring the retained Shdeps archive backup first; automatic cron retries do
not resolve that ambiguous install state.

When the base client Git directory can be discarded, recovery stays a clean
reinitialization rather than a compatibility migration. Dot itself lives
outside `~/.dotfiles`, so reinitialize with the installed `dot`:

```bash
rm -rf ~/.dotfiles
dot init --yes https://github.com/cgraf78/dotfiles.git
```

Dot recreates the canonical separate Git directory and preserves conflicting
worktree files through its normal initialization backup.

Do not rerun the `curl … | bash` shortcut on a host that already has Dot. The
shortcut always runs Dot's installer first, and this repository manages Dot as a
Shdeps `github:release` dependency; the installer refuses that Shdeps-managed
`~/.local/share/cgraf78/dot` directory before initialization starts. Use the
shortcut only on a host without Dot.

## Usage

```bash
dot update                  # sync repos/overlays, merge configs, update deps
dot update -v               # verbose update
dot update --force          # bypass TTL caches and force reinstalls
dot update --cron           # quiet update, skipped when any repo is dirty
dot pull                    # alias for update
dot init REPOSITORY_URL     # initialize or resume the base client repository
dot fetch                   # fetch base + Git overlays
dot push                    # push base + Git overlays
dot status                  # status for base + Git overlays
dot diff                    # diff for base + Git overlays
dot cron                    # show installed cron entries
dot doctor                  # run installation health checks
```

`init`, `update`, `pull`, `cron`, and `doctor` work before the client repo
exists. `fetch`, `push`, `status`, and `diff` require it.

Use plain `git` for raw Git operations on the base repo. The tracked
`~/.local/bin/git` launcher routes `$HOME` and non-repo descendants to the base
client Git directory, while Git and Sapling checkouts and bare repositories
still use real Git:

```bash
git add <file>
git commit
dot push
```

Git overlay repos are regular checkouts and are managed with
`git -C ~/.dotfiles-<name>`.

## Profiles

Profiles strictly aggregate overlays; application configuration never branches
on a profile name. The root repository remains active for every profile:

```text
base   -> personal
editor -> base + nvim
dev    -> editor + dev + work
```

`personal` and `work` remain optional. Selecting one does not make missing
credentials or an unavailable remote fatal. Public `nvim` and `dev` overlays
are required when their profiles are selected.

Choose a profile with a tracked, machine-local, or personal selector record.
Selectors can match a user, a host, or both, so two users on one machine may
choose different profiles. A combined user-and-host match overrides broader
user-only or host-only defaults; conflicting matches at the winning specificity
fail before final overlay mutation. No match uses the root config's
`default_profile`, which defaults to `base`. This repository currently tracks
a root-global `editor` selector. Machine-local or personal records can keep
selected accounts on `dev`. See
[`profile-selectors.d/README.md`](../../../../.config/dot/profile-selectors.d/README.md)
for the data format and safe local-file rules.

Profile changes are convergent in both directions. The next successful update
adds newly selected overlay links and removes only exact managed links from
deselected overlays, restoring lower-layer files where applicable. The update
itself retains cached checkouts, installed packages, and unmanaged files. This
is an activation change, not storage reclamation: the footprint estimates below
describe fresh installations, not the disk use of a machine after it has
previously used a larger profile.

Shdeps payloads are reclaimed automatically instead: the auto-update cron runs
`dot update --cron --force`, which prunes by default, so Dot runs
`shdeps prune -y` itself as the `Prune` stage right after `Tools`. Dot prunes while holding its
update lock, and only after repository sync and overlay linking succeeded, so a
frozen or partially synchronized generation is never pruned; a dependency or
post hook that keeps failing no longer stops orphan cleanup. A cron run skipped
for a dirty worktree or lock contention does not prune, so a host left with
unresolved local edits needs a manual `shdeps prune`, and manual `dot update`
runs never prune. The policy is an environment variable rather than a
`.config/dot/config` key because older Dot releases reject unknown config keys;
a host still running one ignores the variable and skips pruning until its
`Tools` stage installs a Dot release that supports it (the new release takes
effect on the following run). Within one cron interval of a converged update,
every dependency no longer declared for the host loses its Shdeps-managed
state: prune runs the orphan's `uninstall` hook (which may delete files that
hook owns, such as installed fonts), then removes release payloads, managed
checkout links, command and extras links, stamps, and manifest records.
User-owned development clones such as `~/git/<repo>` stay in place, and native
packages are never uninstalled. Because `-y` also bypasses prune's guard
against removing every tracked dependency at once, a run that sees an empty or
unmatched Shdeps config would prune them all.

Run `shdeps prune --dry-run` to preview that removal, or `shdeps prune` to
reclaim immediately. Native packages, Mise toolchains, Nvim data, marketplace
extensions, and cached overlay checkouts require separate deliberate cleanup.

`dot update` resolves profiles in two phases so an available personal overlay
may contribute private selectors without exposing other unselected overlay
configuration. Inspection commands stay offline. `fetch` and `push` operate
only on selected repositories that already exist.

### Footprint expectations

| Profile | Planning footprint |
| --- | --- |
| `base` | about 0.35--0.55 GiB on the Linux GitHub/font-fallback path; the canonical clean fixture measures about 6 MiB of repository/control-plane payload, while the installed JetBrains Mono Nerd Font family accounts for about 223 MiB; a Linux host without a desktop does without the font |
| `editor` | about 0.55--0.75 GiB cumulative; the current active Nvim executable, config, state, cache, and plugin graph add about 186 MiB |
| `dev` | about 2.5--4.5 GiB cumulative before project build outputs |

The resolved integration fixture measures checkout, configuration, and
control-plane payloads for all three profiles. The editor overlay CI
separately measures the active Nvim graph.
The dev range remains an installation estimate rather than a claimed clean
measurement. Optional private overlays, host package-manager stores,
language/package caches, and project build outputs are reported separately or
excluded so machine history does not distort the profile comparison. The base
fallback path may still exceed the original 500 MiB target because the retained
base-owned JetBrains Mono Nerd Font family alone uses about 223 MiB; FiraCode
and MesloLGM remain optional terminal and editor fallbacks that dotfiles do not
install. Native package-manager paths vary by platform and share system stores,
so their exact incremental sizes are reported as platform context rather than
attributed to the profile total.

## Tool Installation and Ownership

`dot update` converges tools through several providers. Each command has one
authoritative owner on a given platform, although the owner may differ between
platforms when package availability, signing, or compatibility requires it.
Fallback providers must not shadow the authoritative installation.

Choose an owner according to the guarantees the tool needs, not merely which
installer is capable of installing it:

| Requirement | Preferred owner |
| --- | --- |
| Current package in an existing trusted system repository | `shdeps:pkg` |
| Portable executable needing a reviewed version and asset digest | mise |
| Repository checkout or automatically updated latest-compatible dependency | `shdeps:github` |
| Special wrapper, asset layout, or lifecycle handling | `shdeps:custom` |
| Neovim plugin code | Lazy |
| Missing editor-local executable on a supported workstation | Mason fallback |
| Project-specific runtime or tool version | Project-local mise config |

Prefer `shdeps:pkg` when the platform package is sufficiently current and
preserves required behavior. Package-manager ownership combines normal
automatic updates with the trusted repository's integrity or authentication
mechanisms and lifecycle.
Do not switch merely because a package name exists: compare it with the current
upstream version, retain documented compatibility floors and bug fixes, and
avoid adding an unrelated third-party repository solely to call an install a
system package. Similar tools with ambiguous package names, such as unrelated
`yq` implementations, also require an explicit package mapping.
For formatters and other output-producing tools, a package can still be
unsuitable when independently advancing platform versions would make results
diverge; keep those tools under one lock or update platform providers together
with compatibility tests.

When no suitable package exists, prefer mise for standalone release binaries
whose version or output affects builds, generated files, CI, or editor behavior.
The tracked `mise.lock` binds installs to reviewed release assets. Prefer Aqua
registry entries, then direct GitHub releases with complete locked platform
coverage; use UBI only for a documented backend-specific exception. A fuzzy
selector such as `latest` remains at its locked version until an intentional
`mise lock --bump` refresh, so lock updates should be reviewed and tested rather
than silently performed during normal convergence. If frequent updates are
desired, use a scheduled reviewed lock-bump workflow rather than weakening the
locked-install contract.

Use `shdeps:github` when repository ownership or automatic latest-compatible
updates are more important than a locked release asset. The generic `github`
method should choose between a release and checkout; force `github:repo` when a
source tree is required and `github:release` when falling back to a checkout
would be incorrect. Prefer upstream-published checksums for release binaries,
but do not treat a checksum downloaded beside an asset as independent publisher
authentication.

Lazy owns Neovim plugin code, not general-purpose language servers, formatters,
or linters. Externally installed commands from shdeps, mise, or the host remain
authoritative. Mason fills only missing editor-local tools where downloads are
supported and stays disabled on Android. A package may remain Mason-owned when
Neovim consumes assets beyond its command, such as `codelldb`'s LLDB libraries.

Avoid ad hoc global Cargo, Go, uv, npm, gem, and similar installs. Declare a
global dependency through shdeps or mise, and use a project-local mise config
when a repository needs its own runtime or tool version. Provider migrations
are complete only after the previous installation and any obsolete tracked
state have a safe retirement path.

## Worktree cleanup

`dot-worktree-gc --older-than 1d` previews cleanup across every managed clone
(`~/.dotfiles`, `~/git/*`, `~/.dotfiles-*`, and the owner of any discovered
checkout). Add `--apply` to act. It deletes local branches proven merged and
removes worktrees whose Git activity is older than the limit (default 14 days,
the doctor's stale window). Age uses the newest checkout-directory, Git HEAD,
index, and reftable activity signal. Days are elapsed 24-hour periods, so
`--older-than 1d` means more than 24 hours. A tool that refreshes a checkout's
index makes it look active again. A clone root whose `.git` is a file counts
too when it is its repository's main checkout (a clone made with
`--separate-git-dir`), and so does one whose `.git` is a symlink to a Git
directory kept elsewhere. A linked
worktree parked under `~/git` (or a `~/.dotfiles-*` root that is a linked
worktree) is not a clone root: its own `.worktrees` is swept only when its
repository is `~/.dotfiles` or a `~/git/*` or `~/.dotfiles-*` clone, so parking
alone never brings a repository into the sweep. If `~/git/worktrees` is itself
a clone, it is swept as a clone, not as a worktree root (a clone at
`~/git/.worktrees` is not swept at all); `~/worktrees` and `~/.worktrees` stay
worktree roots even with a stray `.git`. The command needs Bash 4 or newer, and
it ignores repository-selecting Git variables such as `GIT_DIR` it inherits
from an alias, hook, or launcher, while keeping environment-injected
configuration (`GIT_CONFIG_COUNT` entries such as `url.<base>.insteadOf`
rewrites). Its own Git probes skip the dotfiles `git` launcher for the real Git
behind it (or `DOT_DOCTOR_GIT`); git-tools runs with `PATH` as it is.
`--older-than` takes a decimal day count (leading zeros allowed, zero refused),
and a `--root` that does not exist, or whose path holds a newline or tab, is a
usage error (exit 1).

Every per-repository decision comes from `git cleanup-repo` in git-tools, run
with `--no-update-base --porcelain`, so the sweep never moves a local base and
shares one set of merge proofs and removal gates with every other git-tools
command. A branch goes when Git ancestry, exact content-merge evidence, a
branch tree that landed on the base after its branch point, or (with `gh` and
`jq`) a merged pull request containing its tip proves it; a branch proven only
by ancestry must also be at least a day old by its reflog (or by its tip
commit's date once the reflog has expired; a branch that was never logged has
an unknown age and stays with its checkout, which the doctor marks), and an
open pull request keeps a branch that no local proof covers. A branch whose own
upstream is gone but whose tip GitHub never saw holds unpushed commits and
stays (`unpublished`), as does its checkout; so does one whose pull requests
could not be looked up (`pr-unknown`). An old checkout goes with its proven
branch, or alone, keeping the branch, when its detached HEAD is proven merged,
its own-name upstream is gone (unless that upstream was a default branch,
`main`, `master`, `trunk`, or the remote's recorded `HEAD` target, which a
rename removes, not a landing; the doctor applies the same rule), an
unpublished `.github/cgraf78-actions.lock` repin was superseded on the base,
or, with `--include-closed`, only a closed unmerged pull request contains it.
Main, current, locked, dirty, mid-operation, mid-checkout, and in-use checkouts
stay, as do checkouts with a submodule directory holding content (populated, or
files in an unpopulated one, which status does not show), ones whose HEAD
reflog or own refs (`refs/worktree`, `refs/bisect`, `refs/rewritten`) hold a
commit no branch, tag, remote branch, or the stash reaches (`unique-commits`:
removing the checkout would drop that history; git-tools excuses commits that
were replaced, such as one an amend superseded, as its README details), ones
whose HEAD reflog still has entries in a repository that keeps reflogs in
reftable (git-tools cannot read the history it protects there, so it keeps them
as `uninspectable`; the doctor marks them), and ones holding untracked or
ignored content unless the installed git-tools recognizes it as disposable.
See `git cleanup-repo --help` under WORKTREE PRUNING for the exact cache
rules and repository-local `cleanupRepo.worktreePrunePath` opt-ins.
A checkout moved without `git worktree repair` is labelled for
repair, never as an orphan, and a grouping folder that only holds other
checkouts gets no record. A failed removal reports git-tools' diagnostic when
one names that checkout. A kept branch is listed only when its checkout was
removed without it, whether retired on its own evidence or kept after the
removal because it was checked out again, moved, or a checkout was in flight;
other kept branches are counted in the tally. A clone with no selected checkout
and at most its checked-out branch is skipped without running git-tools. Any
proven-merged local branch other than the base goes, including a stale local
`master` in a repository whose base is `main`; its commits remain reachable
from the base. The exception is a clone whose `origin/HEAD` still names a
branch the upstream renamed: git-tools keeps that old default like the base
until `git fetch origin && git remote set-head origin --auto` refreshes it.
`--no-fetch` proves against local refs and skips pull request evidence; an
unreachable remote falls back to local refs on its own, and then no checkout is
retired on the superseded-Actions-pin evidence, since no open pull request can
be ruled out. A dry run moves no refs: git-tools fetches the remote base
without updating remote-tracking refs, and an orphaned checkout's base is
fetched only with `--apply`, so a dry run proves orphans against the refs
already fetched and `--apply` can retire one the preview kept. When pull
request lookups fail (for example, `gh` is not authenticated), the sweep says
so in one line listing every affected repository; merged-PR evidence is then
missing and those branches stay. The closing tally says what a dry run would
remove and delete, counts checkouts apart from empty leftover directories and
branches, and breaks kept branches down by reason; record fields escape
backslash, tab, and newline as `\\`, `\t`, and `\n`, so every record stays on
one line. The sweep never asks for HTTPS credentials, even through an editor's
askpass helper: a remote that wants them (a deleted or private repository)
counts as unreachable, while configured credential helpers still answer; SSH
passphrase and host-key prompts are left to your SSH setup. A base read from a
clone's `origin/HEAD` is left to git-tools, which on a fetching run follows the
remote's own default branch when the upstream renamed it. A clone with
something to decide (a selected checkout, or a branch other than the one its
main checkout has out) whose remotes yield no base branch (several remotes,
none named `origin`; a remote name with a slash; or no `origin/HEAD` and a
default other than `main`, `master`, or `trunk`) is skipped with a notice. The
base client, fresh or legacy bare, is swept with `$HOME` as its work tree. A
`merge unproven` record does not establish that a pull request is unmerged.
git-tools is not part of the base profile: the dotfiles-dev overlay installs it
through Shdeps as a checkout of its main branch, the sweep asks Shdeps where it
lives (a development clone under `~/git` wins over the install root), and
`GIT_TOOLS_ROOT` can name another checkout. A missing git-tools, or one older
than porcelain interface version 2 (`git cleanup-repo --interface-version`;
version 2 brings the `unique-commits` and `unpublished` gates), skips
repository cleanup with a notice; run `dot update` with the dev profile enabled
to bring it current.

Old empty directories discovered directly under the worktree roots are also
eligible for removal with `rmdir`. Hidden files count as contents, and a file
appearing after inspection makes `rmdir` refuse deletion. Young, in-use, or
known registered directories stay; symlinked candidates do not authorize
empty-target removal. Registration checks cover the base Git directory and
discovered clones under `~/git` and `~/.dotfiles-*`. Once `.git` is missing,
an empty directory cannot identify an owner outside that inventory. The
record therefore says `no known registration`; `rmdir` never deletes the
owner's refs or commits.

A broken linked-worktree pointer is eligible only when its owning repository
still exists, its registration is gone, and every checkout file exactly matches
a snapshot in the base branch's first-parent history. Extra files (including
ignored or hidden files), changed executable permissions, symlink targets, and
hard-linked files prevent removal. Empty directory scaffolding is allowed and
removed only with `rmdir`, which refuses any arriving contents. This path
requires optional Python 3.9 or newer and readable Linux `/proc` process
information; otherwise the checkout stays. Branches, commits, and Git metadata
remain intact.

Applied orphan cleanup moves the verified directory into a private sibling
quarantine, checks it again, and removes individually verified entries with
`unlink` and `rmdir`. A change or removal failure stops cleanup and reports the
quarantine path; inspect that path before recovering any remaining files.
Quarantines are never swept again, but every sweep and the doctor report each
one until it is removed. A checkout whose path holds a newline is reported,
never swept. This is not a filesystem transaction: a process holding an
already-open file can still write between the last check and removal, so stop
writers before cleaning an orphan checkout. Nonempty directories without `.git`
and pointers that cannot establish this proof still require separate
inspection.

## Dependency Docs

This file is the high-level map. Detailed behavior lives beside the files that
own it:

| Area | README |
| --- | --- |
| Dot config directories | [`.config/dot/README.md`](../../../../.config/dot/README.md) |
| Agent rule and playbook prose | [`.config/agent-rules/README.md`](../../../../.config/agent-rules/README.md) |
| Agent rule merge inputs | [`.config/dot/merge-hooks.d/agent-rules/README.md`](../../../../.config/dot/merge-hooks.d/agent-rules/README.md) |
| ds sessions | [`.config/ds/README.md`](../../../../.config/ds/README.md) |
| Overlay repos | [`.config/dot/overlays.d/README.md`](../../../../.config/dot/overlays.d/README.md) |
| Profile selectors | [`.config/dot/profile-selectors.d/README.md`](../../../../.config/dot/profile-selectors.d/README.md) |
| Config merge hooks and cron | [`.config/dot/merge-hooks.d/README.md`](../../../../.config/dot/merge-hooks.d/README.md) |
| Shell loading | [`.config/shell/README.md`](../../../../.config/shell/README.md) |
| Dependency installs | [`.config/shdeps/README.md`](../../../../.config/shdeps/README.md) |
| Ripgrep integration | [`.config/ripgrep/README.md`](../../../../.config/ripgrep/README.md) |
| Nvim editor capability | [`dotfiles-nvim`](https://github.com/cgraf78/dotfiles-nvim) |
| Development capability | [`dotfiles-dev`](https://github.com/cgraf78/dotfiles-dev) |
| tmux config | [`.config/tmux/README.md`](../../../../.config/tmux/README.md) |
| WezTerm integration | [`.config/wezterm/README.md`](../../../../.config/wezterm/README.md) |
| Shared terminal settings and editing workflow | [`.config/terminal/README.md`](../../../../.config/terminal/README.md) |
| macOS Terminal profile | [`.config/dot/merge-hooks.d/terminal/README.md`](../../../../.config/dot/merge-hooks.d/terminal/README.md) |
| iTerm2 profile and preferences | [`.config/dot/merge-hooks.d/iterm2/README.md`](../../../../.config/dot/merge-hooks.d/iterm2/README.md) |
| Command entry points | [`.local/bin/README.md`](../../../../.local/bin/README.md) |
| Client runtime layout | [`.local/lib/dotfiles/README.md`](../../../../.local/lib/dotfiles/README.md) |
| Dotfiles documentation index | [`.local/share/doc/dotfiles/README.md`](README.md) |
| Test runner and client suites | [`.local/lib/dotfiles/tests/README.md`](../../../../.local/lib/dotfiles/tests/README.md) |

## Operating Model

`dot update` is the normal convergence command. It pulls the base repo and all
active overlays, links overlay files, installs dependencies through shdeps,
runs config merge hooks, and refreshes generated state. Installing tools before
hooks lets an overlay add policy and the compatible tool release in one update.

`DOT_UPDATE_JOBS` controls top-level update concurrency for work that can run in
parallel. It defaults to the host CPU count. `DOT_MERGE_JOBS` and
`SHDEPS_JOBS` are narrower overrides; when unset, dot gives both the resolved
`DOT_UPDATE_JOBS` value.

The base dotfiles repo still syncs first. After that, pull-eligible overlay
repos sync in parallel up to `DOT_UPDATE_JOBS`; overlay linking stays ordered
because overlay order controls which file wins when overlays overlap.

Dot's `shdeps_update_policy` controls how the provider is selected. The default
`pinned` policy keeps Dot's lock as the immutable revision and installer trust
boundary. This fleet uses `latest`: each update follows a valid user-owned
`cgraf78/shdeps` development checkout when present, or forces the managed
release path to check for the newest available release through the pinned
bootstrap. Network or metadata failures may retain a compatible last-known-good
managed release; `dot doctor` reports the active policy, selected source, and
revision or fallback diagnostics.

Dependency warnings remain non-fatal, but `dot update` shows their count and
the affected dependency details. For example, a user-owned local checkout that
cannot fast-forward stays untouched and usable while the update reports that it
may be serving stale code.

Required-stage failures are different: repository sync, overlay linking,
dependency installation, and config merge hook failures make `dot update`
return nonzero. The command remains best effort and runs every later safe stage
before returning, so one failed dependency does not prevent config convergence
or cleanup. An initial shdeps bootstrap failure stops before overlay discovery
because platform and host filters are not available safely.

Advisory dependency warnings, optional overlay skips, cron's dirty-worktree
skip, cron lock contention, and best-effort worktree normalization retain a
zero exit status.

After every successful base pull, the standalone runtime reloads the client
configuration in-process before profile resolution, so the remainder of the
command uses any policy the pull changed. A reload failure restores the previous
link generation and fails the update.

Base files use `[ -f ]` guards and ordered config directories so overlays can
contribute extra files without patching base files. Every machine is a peer:
there is no branch sync protocol and no generated ownership marker system.

## Terminal configuration

WezTerm is the primary terminal and the reference behavior. Start terminal
configuration work at [the WezTerm editing map](../../../../.config/wezterm/README.md).
Common font, palette, dimensions, spacing, cursor, history, terminal type, and
portable escape sequences belong in
[`~/.config/terminal/settings.json`](../../../../.config/terminal/settings.json).
Native callbacks and app-specific policy stay in their adapters.

`dot update` applies this source to the managed Dotfiles profiles in macOS
Terminal and iTerm2 and selects them as defaults. WezTerm reads the same data
from the real shared source, with a generated copy for Windows/WSL and a
convenience symlink beside its Lua config.
The [shared guide](../../../../.config/terminal/README.md) explains where to
edit each setting, how to add supported fields, how to test and apply changes,
and which generated files should not be edited directly.

## Common Workflows

Add a base dotfile:

```bash
git add <file>
git commit
dot push
```

Add an overlay dotfile:

```bash
git -C ~/.dotfiles-<name> add home/<path>
git -C ~/.dotfiles-<name> commit
git -C ~/.dotfiles-<name> push
dot update
```

Check readiness before pushing:

```bash
dot status
dot test
dot push
```

On machines where the `dotfiles-dev` overlay is active (it declares `sley`),
also run `sley ready` before pushing.

## Testing

Run all local tests with:

```bash
dot test
```

The standalone Dot provider owns the runner; dotfiles supplies extension suites
under `~/.local/lib/dotfiles/tests/`. Run `dot test --list` for the suite
names available on this machine and `dot test --help` for runner options.
[`.github/dot-test-suites.txt`](../../../../.github/dot-test-suites.txt) is the
literal CI inventory of base suites, and the
[`tests` README](../../../../.local/lib/dotfiles/tests/README.md) covers CI
coverage and the composition gates.
