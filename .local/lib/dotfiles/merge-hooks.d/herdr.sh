# shellcheck shell=bash
dot_hook_source herdr.sh || return

# Herdr's shell keybindings run a login shell that can reset PATH. Bind
# Termnav's portable command token to its resolved public executable. The
# executable is a POSIX shell word inside the profile's TOML basic string.
_herdr_render_keys() {
  local profile=$1 executable=$2 extra=${3:-} key_prefix='command = "' line matched=0
  local word="'${executable//\'/\'\\\'\'}'"
  word=${word//\\/\\\\}
  word=${word//\"/\\\"}
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$key_prefix"'termnav '* ]]; then
      line=$key_prefix$word' '${line#"$key_prefix"'termnav '}
      matched=1
    fi
    printf '%s\n' "$line" || return
    if [[ $line == '[keys]' && -n $extra ]]; then
      printf '%s\n' "$extra" || return
    fi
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
  _herdr_render_keys "$profile" "$executable" "${4:-}"
}

# Settings rewrites name in place. Carry only that native scalar from our
# own simple table, never a host's local theme or the old RGB overlay.
# Add the Night Owl panel only when rendering the managed Terminal theme.
_herdr_render_theme() {
  local config=$1 probe=$2 marker='# dot-managed:herdr-theme-v1' default='"terminal"' name=''
  local navy='#10243A'
  if [[ -f $config && ! -L $config ]]; then
    name=$(awk -v marker="$marker" '
      $0 == marker {
        if ((getline) > 0 && $0 == "[theme]" && (getline) > 0 &&
            /^name = "[a-z0-9][a-z0-9-]*"$/) {
          name = $3
        }
      }
      END { if (name != "") print name }
    ' "$config") || return
  fi
  if [[ -n $name && $name != "$default" ]]; then
    # An older or newer Herdr can have a different set of built-ins.
    # Validate against the installed binary instead of maintaining a list.
    printf '[theme]\nname = %s\n' "$name" >"$probe" || return
    _herdr_check_config "$probe" || name=''
  fi
  name=${name:-$default}
  printf '\n%s\n[theme]\nname = %s\nauto_switch = false\n' "$marker" "$name" || return
  if [[ $name == "$default" ]]; then
    # Use the same shade for the strip and its inactive tab cells.
    printf '\n[theme.custom]\npanel_bg = "%s"\nsurface0 = "%s"\n' "$navy" "$navy"
  fi
}

_herdr_check_config() {
  # Native diagnostics can include literal values from a user's local.toml.
  HERDR_CONFIG_PATH="$1" "$HERDR_BINARY" config check >/dev/null 2>&1
}

# Try one insertion without editing the user's fragment. A native TOML
# duplicate rejects an explicit setting. The legacy toast switch can coexist
# with delivery, so test it independently before adding the canonical default.
_herdr_try_default() {
  local temporary=$1 before=$2 after=$3 key=$4 value=$5 legacy=$6 verify_type=$7
  local candidate="$before$key = $value$after"
  printf '%s\n' "$candidate" >"$temporary" || return 1
  _herdr_check_config "$temporary" || return 1
  if [[ -n $legacy ]]; then
    printf '%s%s = false%s\n' "$before" "$legacy" "$after" >"$temporary" || return 1
    _herdr_check_config "$temporary" || return 1
  fi
  if ((verify_type)); then
    # Text that merely looks like a TOML opening can be inside a string.
    # Adding an invalid enum there would not fail native validation.
    printf '%s%s = "__dotfiles_invalid__"%s\n' "$before" "$key" "$after" >"$temporary" || return 1
    _herdr_check_config "$temporary" && return 1
  fi
  REPLY=$candidate
}

# Within an existing UI table, try both legal relative toast key spellings.
_herdr_try_table_default() {
  local temporary=$1 before=$2 after=$3 key=$4 value=$5 legacy=$6
  _herdr_try_default "$temporary" "$before" "$after" "${key#ui.}" "$value" "${legacy#ui.}" 1 ||
    { [[ $key == ui.toast.* ]] &&
      _herdr_try_default "$temporary" "$before" "$after" "${key#ui.toast.}" "$value" "${legacy#ui.toast.}" 1; }
}

# Try a root dotted key first, then the matching explicit table or inline
# table. Herdr's native parser is the authority on each candidate, including
# table and key aliases. An explicit setting leaves the original text intact.
_herdr_add_default() {
  local base=$1 temporary=$2 key=$3 value=$4 legacy=${5:-} line remainder=$1
  local before='' after table_header='^[[:space:]]*\[[^[]'
  local inline_key='^[[:space:]]*[^#=]*(ui|toast|\\[uU])[^=]*='
  local inline_start inline_end lead inline_tail comma
  if _herdr_try_default "$temporary" "${base%%$'\n'*}"$'\n' $'\n'"${base#*$'\n'}" \
    "$key" "$value" "$legacy" 0; then
    return
  fi
  while [[ -n $remainder ]]; do
    line=${remainder%%$'\n'*}
    remainder=${remainder#"$line"}
    remainder=${remainder#$'\n'}
    after=$'\n'"$remainder"
    if [[ $line =~ $table_header ]]; then
      # Let native validation resolve the table name, including escaped
      # quoted keys, instead of interpreting TOML header syntax ourselves.
      _herdr_try_table_default "$temporary" "$before$line"$'\n' "$after" "$key" "$value" "$legacy" && return
    fi
    if [[ $line =~ $inline_key ]]; then
      inline_start=$before
      inline_tail=$line
      while [[ $inline_tail == *'{'* ]]; do
        lead=${inline_tail%%\{*}'{'
        inline_start+=$lead
        inline_tail=${inline_tail#"$lead"}
        comma=','
        [[ $inline_tail =~ ^[[:space:]]*\} ]] && comma=''
        inline_end="$comma$inline_tail$after"
        _herdr_try_table_default "$temporary" "$inline_start " "$inline_end" "$key" "$value" "$legacy" && return
      done
    fi
    before+="$line"$'\n'
  done
  REPLY=$base
}

merge() (
  _herdr_target || return 0

  local config generation profile temporary status local_config base theme candidate use_default=1
  local adoption='' fragment local_generation
  dot_xdg_path config herdr/config.toml || return
  config=$REPLY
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
  generation=$(dot_file_generation "$config") || {
    dot_hook_warn "  Herdr cannot safely update $config"
    return 1
  }
  dot_sibling_tmp_for "$config" || return
  temporary=$REPLY
  trap 'rm -f -- "$temporary"; if [[ -n $adoption ]]; then rm -f -- "$adoption"; fi' EXIT
  local_config="${config%/*}/local.toml"
  fragment=$local_config
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    if [[ ! -f $config || -L $config ]]; then
      dot_hook_warn "  Herdr cannot adopt a non-regular or symlinked config: $config"
      return 1
    fi
    local_generation=$(dot_file_generation "$local_config") || {
      dot_hook_warn "  Herdr cannot safely adopt settings into $local_config"
      return 1
    }
    dot_sibling_tmp_for "$local_config" || return
    adoption=$REPLY
    cat -- "$config" >"$adoption" || return
    # Identical files can be left by an interrupted adoption. Never guess
    # how to reconcile two distinct user configurations.
    if [[ -e $local_config || -L $local_config ]]; then
      if [[ ! -f $local_config || -L $local_config ]] || ! cmp -s "$adoption" "$local_config"; then
        dot_hook_warn "  Herdr cannot adopt $config over an existing $local_config"
        return 1
      fi
    fi
    fragment=$adoption
  fi
  if ! base=$(_herdr_render "$fragment" "$profile" "$HERDR_TERMNAV_BINARY"); then
    dot_hook_warn '  Herdr config could not be rendered; check local.toml and the installed Termnav profile'
    return 1
  fi
  # Treat the two chords as one contribution. Stock/older Herdr does not
  # recognize the actions, and an older Termnav profile still claims O for
  # worktrees. A native config check detects both cases without version gates.
  local copy_keys=$'copy_last_command_output = "prefix+o"\ncopy_last_n_command_outputs = "prefix+shift+o"'
  candidate=$(_herdr_render "$fragment" "$profile" "$HERDR_TERMNAV_BINARY" "$copy_keys") || return
  printf '%s\n' "$candidate" >"$temporary" || return
  if _herdr_check_config "$temporary"; then
    base=$candidate
  fi
  _herdr_add_default "$base" "$temporary" ui.status_indicators '"symbols"'
  _herdr_add_default "$REPLY" "$temporary" ui.toast.delivery '"herdr"' ui.toast.enabled
  base=$REPLY
  if [[ -f $fragment ]]; then
    # A TOML inline table is sealed. The native parser rejects this probe
    # if any local theme key or subtable already defines that namespace.
    # Ordinary UI settings pass. The probe itself is never published.
    printf 'theme = {}\n%s\n' "$base" >"$temporary" || return
    _herdr_check_config "$temporary" || use_default=0
  fi
  if ((use_default)); then
    if ! theme=$(_herdr_render_theme "$config" "$temporary"); then
      dot_hook_warn '  Herdr could not preserve the selected theme'
      return 1
    fi
    base+=$'\n'"$theme"
  fi
  printf '%s\n' "$base" >"$temporary" || return
  if ! _herdr_check_config "$temporary"; then
    if [[ -n $adoption ]]; then
      dot_hook_warn "  Herdr could not adopt $config; check for conflicts with managed settings (original retained)"
      return 1
    fi
    dot_hook_warn '  Herdr rejected the candidate configuration; check theme and local.toml syntax'
    return 1
  fi
  if [[ -f $config && ! -L $config ]] && cmp -s "$temporary" "$config"; then
    return 0
  fi
  if [[ -n $adoption ]]; then
    # Save the original before replacing it. The generation checks refuse
    # edits made while rendering, including a newly created local fragment.
    [[ $(dot_file_generation "$config") == "$generation" ]] || return 1
    if [[ -e $local_config || -L $local_config ]]; then
      [[ $(dot_file_generation "$local_config") == "$local_generation" ]] || return 1
    else
      dot_commit_tmp_if_generation "$adoption" "$local_config" "$local_generation" || return
    fi
  fi
  dot_commit_tmp_if_generation "$temporary" "$config" "$generation" || return
  dot_hook_log '  Herdr config checked'
)
