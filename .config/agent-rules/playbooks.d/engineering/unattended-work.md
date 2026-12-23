# Unattended and Delegated Work

<!-- agent-rule-id: engineering-unattended-work -->
<!-- agent-rule-trigger: Supervising other agents, or working while the user is away -->

Keep authorized work moving without the user, and notice quickly when it stops.

## Before the user leaves

- List everything you will need from them at once: decisions, logins, and
  permissions. If you need nothing, say so.

## While they are away

- Work through everything already authorized. When one item needs the user,
  record the question with your recommendation and continue with the next item.
- When a choice is reversible and within scope, take the sensible default and
  report it.
- Absence does not widen authorization. Merging, landing, publishing, deleting,
  spending, access changes, and acting on hardware or hosts keep their usual
  rules.

## Supervise workers

- Know each worker's current task and what it does next. When it finishes,
  give it the next one, or close it once its work is saved and no watch depends
  on it.
- Wait on the runtime's completion signal with a time limit, not on the signal
  alone. At the limit, look at the worker itself.
- Tell apart working, waiting on a question or permission prompt, finished with
  nothing next, and dead.
- Never answer a permission prompt for the user. Answer a worker's question only
  from what the user already decided; otherwise pass it on at once.
- Do not disturb a worker that is making progress, and never restart one before
  its state is saved.
- When a shared resource frees up, start the next job only if you are already
  cleared to use it and nobody else holds it.
