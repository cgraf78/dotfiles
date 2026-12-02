#!/usr/bin/env bash
# Hand the selection back to the widget that launched us. A Herdr popup
# belongs to the session, not the client, so a focus change before launch
# must not let a different pane's widget receive the selection.

request=${DOTFILES_ATUIN_REQUEST:-}
[[ $request == /* && -O $request && -f $request/input ]] || exit 1
publish_status() {
  [[ -d $request ]] || return 0
  # The widget can read done as soon as it exists, so publish it atomically.
  printf '%s\n' "$1" >"$request/done.tmp" && mv -- "$request/done.tmp" "$request/done"
}
trap 'publish_status "$?"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' "$$" >"$request/pid" || exit 1
jq -e --arg pane "${DOTFILES_ATUIN_PANE:-}" \
  '$pane != "" and .focused_pane_id == $pane' \
  >/dev/null 2>&1 <<<"${HERDR_PLUGIN_CONTEXT_JSON:-}" || exit 1

{
  IFS= read -r -d '' executable &&
    IFS= read -r -d '' ATUIN_SHELL &&
    IFS= read -r -d '' ATUIN_QUERY &&
    IFS= read -r -d '' ATUIN_SESSION || exit 1
  args=()
  while IFS= read -r -d '' arg; do
    args+=("$arg")
  done
} <"$request/input"
export ATUIN_SHELL ATUIN_QUERY ATUIN_SESSION
"$executable" search ${args[@]+"${args[@]}"} -i 2>"$request/output"
