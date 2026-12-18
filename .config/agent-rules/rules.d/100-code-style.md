# Code Style

<!-- agent-rule-id: global-code-style -->

- Name functions with concise verbs and omit needless affixes.
- Comment intent and non-obvious context generously, including invariants,
  tradeoffs, performance, hardware, workarounds, compliance, algorithms,
  surprising constraints, and cross-system assumptions. Skip narration of
  obvious code. Explain large blocks where needed.
- Use language-native docstrings for classes, public methods, and non-trivial
  private methods. Skip simple accessors and obvious helpers. Follow the
  applicable language playbook's exact conventions.
- Remove stale comments, commented-out code, and debugging leftovers.
