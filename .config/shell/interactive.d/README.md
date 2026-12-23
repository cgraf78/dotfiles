# Base Interactive Shell Layer

These fragments load only for interactive Bash and Zsh sessions after the
environment layer. Base owns aliases, terminal navigation, SSH and Dot helpers,
marks, prompts, and completion caching.

Use `_tool_init` for generated initialization and dependency-owned shell APIs.
It caches output below `XDG_CACHE_HOME` and keeps an unavailable optional tool
from preventing a recovery shell. Selected overlays may contribute fragments
before, between, or after the base fragments, choosing prefixes relative to the
base layers they depend on. Settings for one machine go in an untracked fragment
such as `99-local.sh`, for example `set_hostname_alias "short-host"`.

The prompt also notifies about long commands. Inside tmux or Herdr, a command that ran
for `PROMPT_NOTIFY_SECONDS` (default 30; `0` turns it off) rings the terminal
and marks its pane pending through tmux-tools' `term-notify-sound`, the same
`●` an agent waiting for you shows. A nonzero exit status shows a red `!`
in the window tab and `! exit N` in the pane border instead; visiting the
pane clears the notification and exit status. No notification is sent if
you were looking at that pane when it finished: your most recently used tmux client shows the pane and its
terminal has focus. Interactive programs (an editor, a pager, an fzf picker,
ssh) are normally used from that pane, so they do not notify. In Herdr, the
selected pane never notifies. Commands stopped with Ctrl-C or suspended with
Ctrl-Z, and shells outside tmux and Herdr, never notify.
