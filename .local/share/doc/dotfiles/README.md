# Dotfiles Documentation

This directory contains human-facing documentation owned by the dotfiles
client that is broader than a single config directory. The base repository and
optional overlays publish distinct files into this shared namespace.

- [`dotfiles.md`](dotfiles.md) is the main operating guide for initialization,
  updating, overlays, recovery, and common workflows.
- [Herdr TUI](herdr.md) covers installation, configuration, and attaching to
  local or remote sessions alongside the default tmux workflow.
- [Herdr Core and hc-tui](herdr-core.md) covers the independent opt-in Core
  runtime, exact terminal and agent controls, configuration and updates.
- Terminal configuration work starts at the [WezTerm editing map](../../../../.config/wezterm/README.md); the [shared guide](../../../../.config/terminal/README.md) describes the common source and native profile adapters.
- Optional overlays may add sibling documents or their own subtrees. The base
  client intentionally leaves those names unowned so composed installations do
  not collide.

Prefer colocated README files beside implementation or config when the guidance
only applies to that directory. Use this directory for cross-cutting guides,
operational notes, or design records that need more room than a local README.
The [Dotfiles operations playbook](../../../../.config/agent-rules/playbooks.d/dotfiles/operations.md#place-documentation)
sets the layout for new guides, plans, and specs.
