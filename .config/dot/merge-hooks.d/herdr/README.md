# Herdr

The `herdr` merge hook generates configuration for supported user accounts
from the installed Termnav `examples/herdr.toml` asset. That release owns the
key map. An optional `local.toml` beside Herdr's runtime config contributes
host-local settings before the key map. This hook never starts a Herdr server.

See [the Herdr setup and adoption guide](../../../../docs/herdr.md).
