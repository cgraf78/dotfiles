# shellcheck shell=bash
dot_doctor_source doctor.d/lib/compat.sh || return
dot_doctor_source herdr.sh || return

doctor() {
  _herdr_target || return 0
  _dr_section 'Herdr Core'
  local target=$REPLY tool executable expected actual allowed config root remote_command channel installed_channel waiting
  for tool in hc hc-tui; do
    executable=$(type -P "$tool") || {
      _dr_hint_row warn "$tool is unavailable" '' 'Run dot update.'
      continue
    }
    root=$(readlink "$executable") || root=''
    waiting=''
    expected=''
    _hc_program "$tool" && _hc_verified "$tool" "$REPLY" && expected=$REPLY
    _hc_program "$tool" && _hc_waiting "$REPLY" && _hc_verified "$tool" "$REPLY" && waiting=$REPLY
    if [[ $tool == hc ]]; then
      _hc_core_channel "$target" && channel=$REPLY || channel='invalid'
      _hc_core_version_channel "$expected" && installed_channel=$REPLY || installed_channel='invalid'
    fi
    allowed=0
    _hc_program "$tool" && _santa_allows "$REPLY" || allowed=$?
    actual=''
    if ((allowed == 0)) && [[ -n $expected ]]; then
      actual=$(_dr_run_bounded 5 "$executable" --version 2>/dev/null) || actual=''
    fi
    if ((allowed)); then
      _dr_hint_row warn "$tool was not started" '' 'If Santa refuses it, run dot update in a terminal and approve it in the Santa window.'
    elif [[ -n $waiting && $waiting != "$expected" ]]; then
      _dr_hint_row warn "$tool $waiting waits" "$actual" 'Run dot update in a terminal and approve the release in Santa.'
    elif [[ $tool == hc && -n $expected && $channel != "$installed_channel" ]]; then
      _dr_hint_row warn 'hc selected channel differs from the installed release' "$actual" 'Check DOTFILES_HC_CHANNEL and run dot update.'
    elif [[ -n $expected && $actual == "$tool $expected" ]]; then
      _dr_ok "$tool executable" "$(_dr_tilde "$executable")"
    else
      _dr_hint_row warn "$tool release could not be verified" "$actual" 'Run dot update when the latest release is available.'
    fi
    if [[ $tool == hc ]]; then
      remote_command=$(type -P herdr-core) || remote_command=''
      if [[ -n $remote_command && $remote_command -ef $executable &&
        ${executable%/*}/herdr-core -ef $executable ]]; then
        _dr_ok 'herdr-core remote command' "$(_dr_tilde "$remote_command")"
      else
        _dr_hint_row warn 'herdr-core remote command does not match hc' '' 'Run dot update and check for a conflicting unmanaged executable.'
      fi
    elif [[ $tool == hc-tui ]]; then
      if [[ $root != /* || ${root##*/} != launch ]] ||
        ! cmp -s "$root" "$HOME/.local/lib/dotfiles/hc-tui-launch"; then
        _dr_hint_row warn 'hc-tui is missing the managed configuration launcher' '' 'Check the unmanaged command before running dot update.'
      fi
    fi
  done
  dot_xdg_path config hc-tui/config.toml || return
  config=$REPLY
  if [[ -L $config || -L ${config%/*} ||
    $config -ef ${config%/*/*}/herdr/config.toml ]]; then
    _dr_hint_row fail 'Core TUI config is linked' "$(_dr_tilde "$config")" 'Keep this file independent of legacy Herdr.'
  elif [[ -f $config ]]; then
    _dr_ok 'independent Core TUI config' "$(_dr_tilde "$config")"
  else
    _dr_hint_row info 'Core TUI config uses client defaults' '' 'Run dot update when the Termnav Core profile is available.'
  fi
}
