# Design Principles

<!-- agent-rule-id: global-design-principles -->

- Compose small, readable, single-purpose parts with clear names and
  boundaries. Give callers an API that expresses intent and hides shared
  state and implementation.
- When a second consumer needs a value, convention, decision, or logic,
  give it one owner and reuse that API. Wait for a real second use to abstract.
- Give durable identifiers (persisted strings, API events, phase keys, and
  manifest methods) one owning module. Import its constants or helpers.
- Keep machine behavior independent of display text. Use structured keys,
  enums, statuses, typed reasons, or metadata for decisions, summaries, APIs,
  grouping, ordering, and rendering. Render prose at the output boundary.
- Revalidate every handle a delayed callback uses. Timers, deferred work, and
  completions can outlive resources.
- Guard timers and event loops with an in-flight flag to skip overlapping
  runs and avoid unbounded queues.
- Sandbox normal code in a separate process or scope. Strip only what
  interferes with isolation.
