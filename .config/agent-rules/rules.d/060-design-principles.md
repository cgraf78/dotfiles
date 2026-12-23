# Design Principles

<!-- agent-rule-id: global-design-principles -->

- Compose small, readable, single-purpose parts with clear names and
  boundaries. Give callers an API that expresses intent and hides shared
  state and implementation.
- Give each durable identifier one owning module. Give a value, convention,
  decision, or logic one owner when a second consumer needs it, not before, and
  reuse that API.
- Keep machine behavior independent of display text. Use structured keys,
  enums, statuses, typed reasons, or metadata for decisions, summaries, APIs,
  grouping, ordering, and rendering. Render prose at the output boundary.
