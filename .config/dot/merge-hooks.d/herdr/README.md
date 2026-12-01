# Herdr

The `herdr` merge hook generates configuration for supported user accounts
from the installed Termnav `examples/herdr.toml` asset. That release owns the
key map. An optional `local.toml` beside Herdr's runtime config contributes
host-local settings before the key map. The hook generates a Night Owl theme
from the shared terminal palette, unless a local theme replaces it. It also
defaults to status symbols and in-client notification toasts. Explicit local
`ui.status_indicators`, `ui.toast.delivery`, and legacy `ui.toast.enabled`
settings take precedence for the corresponding setting. This hook never starts
a Herdr server.

## Adding a theme

Save native Herdr `[theme]` and optional `[theme.custom]` settings in
`themes/<name>.toml`. Put that name in the `theme` selector, using lowercase
letters, digits, and hyphens. Use a `.jq` generator instead of TOML only
when you want to derive colors from the shared terminal settings, as Night
Owl does. Do not use both extensions for the same name. Run `dot update`
and reload the session. For a host-only change, use `local.toml` beside the
generated config and leave the tracked selector alone.

See [the Herdr setup and adoption guide](../../../../docs/herdr.md).
