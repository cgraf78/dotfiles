# shellcheck shell=bash
dot_hook_source herdr.sh || return

# Herdr's shell keybindings run a login shell that can reset PATH. Bind
# Termnav's portable command token to its resolved public executable. The
# executable is a POSIX shell word inside the profile's TOML basic string.
_herdr_render_keys() {
  local profile=$1 executable=$2 key_prefix='command = "' line matched=0
  local word="'${executable//\'/\'\\\'\'}'"
  word=${word//\\/\\\\}
  word=${word//\"/\\\"}
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$key_prefix"'termnav '* ]]; then
      line=$key_prefix$word' '${line#"$key_prefix"'termnav '}
      matched=1
    fi
    printf '%s\n' "$line" || return
  done <"$profile"
  ((matched))
}

# A local contribution precedes the Termnav profile so top-level settings
# (such as onboarding) stay top-level. Native validation rejects TOML table
# collisions before publication rather than trying to rewrite a local file.
_herdr_render() {
  local local_config=$1 profile=$2 executable=$3
  printf '%s\n' "$_HERDR_CONFIG_MARKER" || return
  if [[ -e $local_config || -L $local_config ]]; then
    [[ -f $local_config && -r $local_config ]] && cat -- "$local_config" || return 1
  else
    printf 'onboarding = false\n' || return
  fi
  printf '\n' || return
  _herdr_render_keys "$profile" "$executable"
}

merge() (
  _herdr_target || return 0

  local config generation profile temporary status
  dot_xdg_path config herdr/config.toml || return
  config=$REPLY
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    dot_hook_warn "  preserving unmanaged Herdr config: $config (see docs/herdr.md)"
    return 0
  fi
  _herdr_probe || {
    status=$?
    # Dot permits provider-disabled clients. An absent user-managed tool
    # belongs in doctor, not their update output. Shdeps reports its own
    # installation errors. A present, incompatible binary is different.
    ((status == _HERDR_MISSING)) && return 0
    dot_hook_warn "  Herdr: $REPLY"
    return 1
  }
  if ! _herdr_termnav_profile; then
    # Normal dependency refresh may keep a cached older Termnav release.
    dot_hook_warn '  Herdr: the Termnav Herdr profile is missing; use dot update -f to refresh now'
    return 0
  fi
  profile=$REPLY

  umask 077
  mkdir -p -- "${config%/*}" || return
  generation=$(dot_file_generation "$config") || return
  # The target could have appeared while resolving the prerequisites. The
  # conditional publish still compares this generation after validation.
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    dot_hook_warn "  preserving unmanaged Herdr config: $config"
    return 0
  fi
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"' EXIT
  if ! _herdr_render "${config%/*}/local.toml" "$profile" "$HERDR_TERMNAV_BINARY" >"$temporary"; then
    dot_hook_warn '  Herdr config could not be rendered; check local.toml and the installed Termnav profile'
    return 1
  fi
  # Native parser errors can include literal values from the account's
  # local.toml. Keep those out of unattended update logs.
  if ! HERDR_CONFIG_PATH="$temporary" "$HERDR_BINARY" config check >/dev/null 2>&1; then
    dot_hook_warn '  Herdr rejected the candidate configuration; check local.toml for syntax errors or conflicting keys'
    return 1
  fi
  if [[ -f $config && ! -L $config ]] && cmp -s "$temporary" "$config"; then
    return 0
  fi
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Herdr config checked'
)
