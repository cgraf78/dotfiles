# shellcheck shell=bash
dot_doctor_source doctor.d/lib/compat.sh || return
dot_doctor_source herdr.sh || return

doctor() {
  _herdr_target || return 0
  _dr_section 'Herdr'

  local config display status
  _herdr_probe _dr_run_bounded 5 || {
    status=$?
    if ((status == _HERDR_MISSING)); then
      _dr_hint_row warn 'Herdr executable is unavailable' "$REPLY" \
        'Run dot update, or install Herdr before use if dependency management is disabled.'
    elif ((status == _HERDR_REFUSED || status == _HERDR_UNKNOWN)); then
      _dr_hint_row warn 'Herdr was not started' "$REPLY" 'If Santa refuses it, run dot update in a terminal and approve it in the Santa window.'
    elif _herdr_left_in_place _dr_run_bounded 5; then
      _dr_hint_row info "$REPLY stays until its update" '' \
        'The pinned version is not in the release folder.'
    else
      _dr_hint_row fail 'Herdr prerequisite failed' "$REPLY" 'Run dot update and check PATH.'
    fi
    return
  }
  _dr_ok 'pinned Herdr executable' "$(_dr_tilde "$HERDR_BINARY")" || return
  if ! _herdr_termnav_profile _dr_run_bounded 5; then
    _dr_hint_row warn 'Termnav Herdr profile is missing' '' 'Run dot update -f to refresh Termnav now.'
    return
  fi
  dot_xdg_path config herdr/config.toml || return
  config=$REPLY
  display=$(_dr_tilde "$config") || return
  if [[ -e $config || -L $config ]] && ! _herdr_config_owned "$config"; then
    _dr_hint_row warn 'existing Herdr configuration is unmanaged' "$display" \
      'Run dot update to adopt it. See ~/.local/share/doc/dotfiles/herdr.md if adoption is blocked.'
  elif [[ ! -f $config ]]; then
    _dr_hint_row fail 'managed Herdr configuration is missing' "$display" 'Run dot update.'
  elif HERDR_CONFIG_PATH="$config" _dr_run_bounded 5 "$HERDR_BINARY" config check >/dev/null 2>&1; then
    _dr_ok 'managed Herdr configuration is valid' "$display"
  else
    _dr_hint_row fail 'managed Herdr configuration is invalid' "$display" \
      'Run herdr config check for diagnostics, then correct your local.toml and run dot update.'
  fi
}
