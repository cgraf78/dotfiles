# Stateful Test Isolation

<!-- agent-rule-id: testing-stateful-application-isolation -->
<!-- agent-rule-trigger: Testing applications or plugins that can write user configuration, state, cache, sessions, history, or credentials -->

Run stateful tests without reading or modifying the user's live application
state. Core runtime isolation flags may not cover plugin-owned persistence.

- Inventory every persistent channel the process can use: `HOME`, XDG config,
  data, state, and cache roots, application-specific directories, sessions,
  history, credential stores, and plugin-managed files.
- Redirect writable channels to invocation-owned temporary roots. Disable
  persistence hooks explicitly when the test does not need them.
- Sandbox normal code in a separate process or scope. Strip only what
  interferes with isolation.
- Do not assume one application's clean-start flag isolates extensions or
  plugins. Inspect the loaded configuration and persistence owners.
- tmux tests use a private `tmux -L` or `-S` server with `-f /dev/null`, and
  abort on an empty pane id; never the user's server. Pass the same `-L` or
  `-S` to every `tmux-pane` call: pane ids repeat across servers.
- Tests that launch or interact with Herdr TUI or Herdr Core use invocation-owned
  XDG configuration, data, state, cache, and runtime roots, a unique named
  session, and isolated client configuration. Clear inherited session, socket,
  and terminal identifiers that could target a live server. With Herdr TUI,
  an explicit `--session` derives the socket from its configuration root. With Core,
  select the test's `HC_SESSION` and `HC_SOCKET` before any command that can
  start a server. Resolve and verify the test socket before interacting with
  or stopping its server. Pane and terminal IDs can repeat across sessions.
  See `~/.local/share/doc/dotfiles/herdr.md` and `herdr-core.md` in that
  directory for runtime-specific targeting and client configuration.
- Exercise startup, normal exit, failure, and forced termination where each can
  publish state.
- Assert that expected isolated state is empty or contains only declared
  fixtures and that live user paths are unchanged.
- Clean only invocation-owned temporary state. Preserve it on failure when it is
  needed for diagnosis, without exposing credentials or private content.
