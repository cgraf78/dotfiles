# shellcheck shell=bash
dot_doctor_source doctor.d/lib/compat.sh || return
dot_doctor_source herdr.sh || return

doctor() {
  _herdr_enrolled || return 0
  _dr_section 'Herdr'

  local config display
  if ! _herdr_probe _dr_run_bounded 5; then
    _dr_hint_row fail 'Herdr prerequisite failed' "$REPLY" 'Run dot update and check PATH.'
    return
  fi
  _dr_ok 'pinned Herdr executable' "$(_dr_tilde "$HERDR_BINARY")" || return
  if ! _herdr_termnav_profile _dr_run_bounded 5; then
    _dr_hint_row fail 'Termnav Herdr profile is missing' '' 'Update Termnav with dot update.'
    return
  fi
  dot_xdg_path config herdr/config.toml || return
  config=$REPLY
  display=$(_dr_tilde "$config") || return
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    _dr_hint_row warn 'existing Herdr configuration is unmanaged' "$display" \
      'Keep it as-is or follow the separate adoption steps in docs/herdr.md.'
  elif [[ ! -f $config ]]; then
    _dr_hint_row fail 'managed Herdr configuration is missing' "$display" 'Run dot update.'
  elif HERDR_CONFIG_PATH="$config" _dr_run_bounded 5 "$HERDR_BINARY" config check >/dev/null 2>&1; then
    _dr_ok 'managed Herdr configuration is valid' "$display"
  else
    _dr_hint_row fail 'managed Herdr configuration is invalid' "$display" \
      'Run herdr config check for diagnostics, then correct your local.toml and run dot update.'
  fi
}
