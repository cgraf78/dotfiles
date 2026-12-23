# Adversarial Review

<!-- agent-rule-id: review-adversarial-fresh-eyes -->
<!-- agent-rule-trigger: Planning or completing non-trivial work, or starting changes to process lifecycles, networking, connection handling, concurrency, hooks, or guards -->

Before calling work complete, run a mix of adversarial expert subagent
reviewers by default; only a truly small change (below) may instead get a
named self-review. Give those reviewers complementary domain expertise and
distinct axes instead of asking several generalists the same broad question.

- Use this for implementation, refactoring, debugging, design changes,
  configuration changes, and durable documentation/rule updates.
- For changes to process lifecycles, networking or connection handling,
  concurrency, or the behavior of hooks or guards, have reviewers challenge
  a short written design before implementation. Cover the approach, failure
  modes, and compatibility. Still review the finished change.
- Also have the plan reviewed before building when it spans several pull
  requests or the user asked for a plan. Bring them the reviewed version.
- Scale the review to risk. A truly small change is a typo, comment, or
  formatting fix, or a one-line change whose effect is confined to its stated
  target; rewording a rule or playbook changes agent behavior and is not
  truly small. Add reviewers and axes for broad, security-sensitive,
  cross-repo, workflow, data-migration, or high-blast-radius changes.
- Call a self-review a self-review, not fresh-eyes or independent review. Those
  terms require a reviewer that did not produce the work.
- Assign concrete axes such as correctness, edge cases, concurrency,
  security/privacy, maintainability, tests/CI, developer experience,
  compatibility, and adherence to these agent rules.
- Always cover side effects: give one reviewer, or the self-review, a dedicated
  axis for behavior changes outside the stated scope, such as other hosts or
  platforms, inherited environment, exit codes, performance, and user
  overrides.
- Each reviewer ends with an explicit verdict on its axes.
- Ask reviewers to look for reasons the work is wrong, incomplete,
  over-scoped, brittle, under-tested, or inconsistent with existing design
  principles. Do not ask for praise or generic approval.
- Treat reviewer output as evidence to triage, not as truth. Validate material
  findings against the code and discard low-confidence or change-for-change's
  sake suggestions.
- After actionable fixes, rerun affected checks. Start another round only when
  the last one found a blocker, the change was materially altered since, or the
  user asked for one. A blocker is a wrong result, data loss, a security or
  privacy hole, a broken contract, a harmful side effect, or missing coverage
  of a real risk. For high-risk work, that round uses a reviewer who has not
  seen the change.
- Stop when a round finds no blockers and nothing material changed since. Fix a
  nit only in lines you are already changing, and never start a round for nits.
- Say in your final report, without being asked, which axes were reviewed, how
  many rounds ran, the verdict, and what changed because of it. If no review
  ran, say so and why.
- Do not delegate when the user explicitly asks for no extra review, the work
  is an urgent operational command, the runtime cannot run subagents, the
  reviewer would need unavailable tools or private context, or the workflow
  must run in the main session. In those cases, do a named self-review pass
  over the relevant axes and state that limitation in the completion summary.
