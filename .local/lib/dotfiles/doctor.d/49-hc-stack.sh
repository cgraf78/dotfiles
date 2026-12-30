# shellcheck shell=bash
dot_doctor_source doctor.d/lib/compat.sh || return
dot_doctor_source herdr.sh || return

doctor() {
  _herdr_target || return 0
  _dr_section 'Herdr Core'
  local target=$REPLY tool executable expected actual allowed config root remote_command channel waiting
  for tool in hc hc-tui; do
    executable=$(type -P "$tool") || {
      _dr_hint_row warn "$tool is unavailable" '' 'Run dot update.'
      continue
    }
    root=$(readlink "$executable") || root=''
    waiting=''
    if [[ $tool == hc ]]; then
      expected=''
      _hc_program hc && _hc_core_verified "$REPLY" && expected=$REPLY
      _hc_core_channel "$target" && channel=$REPLY || channel='invalid'
      [[ -z $root ]] || { _hc_core_verified "${root%/*}/waiting" && waiting=$REPLY || :; }
    else
      expected=$(awk -v name="$tool" '$1 == name && NF == 2 {print $2}' \
        "$HOME/.config/shdeps/hooks.d/hc-stack-build.lock") || return
    fi
    allowed=0
    _hc_program "$tool" && _santa_allows "$REPLY" || allowed=$?
    actual=''
    if ((allowed == 0)) && [[ $tool != hc || -n $expected ]]; then
      actual=$(_dr_run_bounded 5 "$executable" --version 2>/dev/null) || actual=''
    fi
    if ((allowed)); then
      _dr_hint_row warn "$tool was not started" '' 'If Santa refuses it, run dot update in a terminal and approve it in the Santa window.'
    elif [[ $tool == hc && -n $waiting && $waiting != "$expected" ]]; then
      _dr_hint_row warn "hc $waiting waits" "$actual" 'Run dot update in a terminal and approve the release in Santa.'
    elif [[ $tool == hc && -n $expected &&
      ($channel == invalid || ($channel == followcat && $expected != *-followcat.*) ||
      ($channel == official && $expected == *-followcat.*)) ]]; then
      _dr_hint_row warn 'hc selected channel differs from the installed release' "$actual" 'Check DOTFILES_HC_CHANNEL and run dot update.'
    elif [[ -n $expected && $actual == "$tool $expected" ]]; then
      _dr_ok "$tool executable" "$(_dr_tilde "$executable")"
    elif [[ -n $root && -f ${root%/*}/waiting ]]; then
      _dr_hint_row warn "$tool version differs from the pin" "$actual" "Run dot update in a terminal. If $tool $expected waits, approve it in the Santa window."
    elif [[ $tool == hc ]]; then
      _dr_hint_row warn 'hc release could not be verified' "$actual" 'Run dot update when the selected Core release is available.'
    else
      _dr_hint_row warn "$tool version differs from the pin" "$actual" 'Run dot update when the pinned release is available.'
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
