# Agent Rule Maintenance

<!-- agent-rule-id: agent-rules-maintenance -->
<!-- agent-rule-trigger: Adding, moving, auditing, or changing agent rules or playbooks -->

Treat rule sources as a routed policy system. Preserve one canonical owner,
keep always-loaded context small, and verify the installed aggregate rather
than editing generated outputs.

## Find the owner

- Resolve the canonical source before editing. Generated runtime targets,
  manifest outputs, and overlay links are consumers, not edit locations.
- Put broadly reusable and publicly safe guidance in the base dotfiles
  repository. Put guidance for a tool that only a capability overlay (such as
  dev) installs in that overlay, so hosts without the tool never load it. Put
  private non-work context in the personal overlay and employer-specific
  context in the work overlay.
- Search existing rule IDs, triggers, and prose before adding a new rule.
  Extend the existing owner when the subject already has one.
- Rule and playbook trees contain symlinked files. If a content search over
  them returns empty, list the directories directly instead of trusting it.

## Choose the loading boundary

- Keep only concise requirements that affect nearly every task in `rules.d/`.
  Put procedures, command recipes, platform details, and domain-specific
  failure handling in a playbook.
- Keep a safety requirement always loaded when missing it before an action
  could cause data loss, credential exposure, or an unintended remote change.
- The worktree and fresh-eyes anchors are deliberately repeated in the core
  rules because agents missed their broad playbook triggers in trials; do not
  deduplicate them into playbooks alone.
- Give each playbook one precise action-oriented trigger and a globally unique
  stable rule ID. Avoid broad triggers that load unrelated guidance.
- A playbook that agents reach through a core rule or another playbook can name
  that text's rule ID in an `agent-rule-parent` line after its trigger. It then
  has no index line, so put its trigger words in the parent's text, and the
  distinctive ones in the parent's own trigger when that is a playbook.
- Put required safety, authorization, and verification steps first, so they are
  visible even when a runtime returns only a preview of a long playbook.
- When adding always-loaded prose, review the aggregate context cost and look
  for equal or larger task-specific detail that can move behind a trigger.
- Keep compatibility and provider mechanics in their owning documentation;
  rules should state the behavioral contract an agent must follow.

## Decide what deserves a playbook

- Promote guidance when it recurs across materially different tasks, encodes a
  hard safety or authorization boundary, captures a non-obvious decision
  procedure, or identifies an authoritative owner or verification path that
  agents would otherwise repeatedly rediscover.
- Express a candidate as `trigger -> decision or procedure -> failure prevented
  -> verification`. If one of those parts is missing, retain the observation in
  documentation or durable memory until the workflow is clear.
- Do not promote guidance merely because an incident was difficult, a command
  was useful once, or current host, version, path, identifier, address, and
  workaround details are worth remembering.
- Keep repository and service facts in their authoritative documentation. Keep
  point-in-time evidence in the task's notes, and uncertain but lasting
  observations in durable memory, rather than turning them into behavioral
  policy.
- One demonstrated hard safety boundary can justify promotion. Otherwise prefer
  evidence from multiple independent tasks before generalizing.

## Curate the playbook set

- Review recent user corrections, rollbacks, repeated investigations, durable
  memory, and session summaries by reusable workflow rather than by incident.
- Classify each candidate as already covered, an existing-playbook refinement, a
  new playbook, documentation or memory only, or a one-off to discard.
- Prefer extending the existing topical owner when its trigger already matches.
  Create a new playbook only for a cohesive procedure with a distinct trigger.
- Audit older playbooks for duplication, conflicting instructions, stale facts,
  broad triggers, misplaced private content, and procedures that should move to
  authoritative product or repository documentation.
- Narrow, merge, split, move, or retire playbooks when their loading boundary no
  longer matches actual tasks. Verify that historical motivating tasks would
  load the new route and unrelated tasks would not.
- When splitting a playbook, compare the old and new text for lost requirements.
  For a new playbook, a split, or a changed trigger, have an independent agent
  route two relevant tasks and one unrelated task using the candidate index.
  Review playbooks flagged by `dot doctor` for size using actual single-file
  read evidence and task scope; a size warning alone does not require a split.
- Lead with durable behavior and decision criteria. Include exact commands only
  when their form is itself stable; avoid turning playbooks into system
  inventories.

## Change and verify

- For cross-repository changes, separate provider and consumer pull requests,
  state their dependency, and land them in the safe order.
- When renaming or moving a heading, file, or rule ID, search its consumers
  and verify their references. Run `rumdl check --enable MD051,MD057` on the
  whole affected playbook source tree, so inbound broken links are checked
  too. If the linter is unavailable, verify the affected links directly.
- Run the focused agent-rule validation from the source checkout, then the full
  dotfiles test suite required by repository policy.
- Before landing an added, removed, renamed, or moved rule or playbook, a
  changed ID, trigger, or parent, or any change to `rules.d/` text, run
  `agent-rules-size WORKTREE...` with every worktree the change touches. It
  renders them in isolation with the current base and other active overlays.
  Record provider validation and the total size in the pull request's Testing
  section, but not the sizes per layer, which name private overlays.
- For an ad hoc render, use a temporary manifest, temporary targets, and an
  absolute, private `XDG_STATE_HOME`, as `agent-rules-test` does. The publisher
  uses its state directory to find and remove previously managed targets
  omitted from the manifest. A temporary manifest alone can remove live rules.
- Run `dot update` after source changes land. Verify the generated playbook
  index, runtime targets, overlay links, and provider validation from installed
  state.
- Review the final aggregate for duplicated instructions, broken paths,
  accidental private content, and unnecessary always-loaded growth.
