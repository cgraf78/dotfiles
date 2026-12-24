# shellcheck shell=bash
dot_hook_source merge-hooks.d/lib/compat.sh || return

# shellcheck shell=bash
# Merge iTerm2 settings from dotfiles into the local iTerm2 config.
# Runs during standalone Dot client convergence.
# macOS only — no-ops silently on other platforms.
#
# Declarative sources:
#   1. Dynamic Profiles — ordered JSON fragments under iterm2/profiles.d/ are
#      copied into ~/Library/Application Support/iTerm2/DynamicProfiles/.
#   2. Global preferences — ordered TSV fragments under iterm2/defaults.d/
#      become `defaults write` calls for settings that live outside profiles.

_iterm2_profile_output_name() {
  local src="$1" base
  base="$(basename "$src")"
  if [[ "$base" =~ ^[0-9]+-(.+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' "$base"
  fi
}

# Render dynamic profiles, installing every fragment before reporting. A single
# failed copy must fail the step even when a later copy succeeds. With no
# fragments declared there is nothing to install, so a missing destination
# directory is success rather than failure.
_iterm2_profiles() {
  local src dst_dir dst tmp guid
  dst_dir="$HOME/Library/Application Support/iTerm2/DynamicProfiles"

  local -a fragments=()
  while IFS= read -r src; do
    fragments+=("$src")
  done < <(dot_hook_family_files_matching iterm2/profiles.d '*.json' '*.replace/*.json')
  ((${#fragments[@]} > 0)) || return 0

  command -v python3 >/dev/null 2>&1 || return 1
  mkdir -p "$dst_dir" || return 1

  local status=0 added
  for src in "${fragments[@]}"; do
    dst="$dst_dir/$(_iterm2_profile_output_name "$src")"
    added=1
    [[ ! -e "$dst" ]] || added=0
    dot_sibling_tmp_for "$dst_dir/.${dst##*/}" || return 1
    tmp="$REPLY"
    if ! guid=$(python3 "${BASH_SOURCE[0]%/*}/lib/iterm2-profile.py" \
      --source "$src" --settings "$HOME/.config/terminal/settings.json" --output "$tmp"); then
      rm -f "$tmp"
      status=1
      continue
    fi
    # iTerm2 watches this directory. Hidden staging plus atomic publication
    # prevents its loader from observing partially written JSON.
    if dot_config_files_equal "$tmp" "$dst"; then
      rm -f "$tmp"
    elif ! dot_commit_tmp "$tmp" "$dst"; then
      rm -f "$tmp"
      status=1
      continue
    fi
    if [[ -n "$guid" ]]; then
      _iterm2_default_guid="$guid"
      _iterm2_default_added="$added"
    fi
  done
  return "$status"
}

_iterm2_has_profiles() {
  local src

  while IFS= read -r src; do
    return 0
  done < <(dot_hook_family_files_matching iterm2/profiles.d '*.json' '*.replace/*.json')
  return 1
}

_iterm2_has_defaults() {
  local source
  while IFS= read -r source; do
    return 0
  done < <(dot_hook_family_files_matching iterm2/defaults.d '*.tsv' '*.replace/*.tsv')
  return 1
}

# Write one iTerm2 global preference row via defaults.
_iterm2_write_default() {
  local defaults_command="$1" domain="$2" key="$3" type="$4" value="$5"

  case "$type" in
    bool) "$defaults_command" write "$domain" "$key" -bool "$value" ;;
    int) "$defaults_command" write "$domain" "$key" -int "$value" ;;
    string) "$defaults_command" write "$domain" "$key" -string "$value" ;;
    plist) "$defaults_command" write "$domain" "$key" "$value" ;;
    *)
      dot_hook_warn "    warning: unsupported iTerm2 defaults type: $type"
      return 1
      ;;
  esac
}

# Write iTerm2 global preferences via declarative TSV fragments.
_iterm2_defaults() {
  local source line domain key type value extra defaults_command status=0

  _dot_account_scoped_command \
    "iTerm2 defaults" defaults "${DOT_TEST_DEFAULTS:-}" || return 0
  defaults_command="$REPLY"

  while IFS= read -r source; do
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" =~ ^[[:space:]]*$ ]] && continue
      [[ "$line" =~ ^[[:space:]]*# ]] && continue

      IFS=$'\t' read -r domain key type value extra <<<"$line"
      if [[ -z "$domain" || -z "$key" || -z "$type" || -z "$value" || -n "$extra" ]]; then
        dot_hook_warn "    warning: malformed iTerm2 defaults row in $source"
        status=1
        continue
      fi

      value="${value//\\n/$'\n'}"
      _iterm2_write_default "$defaults_command" "$domain" "$key" "$type" "$value" || status=1
    done <"$source" || status=1
  done < <(dot_hook_family_files_matching iterm2/defaults.d '*.tsv' '*.replace/*.tsv')
  return "$status"
}

# Select a successfully published profile when it is new here, then verify the
# persisted selection. Later the choice is the user's: only a missing default is
# filled in again.
_iterm2_select_default() {
  [[ -n "$_iterm2_default_guid" ]] || return 0
  local defaults_command current
  _dot_account_scoped_command \
    "iTerm2 default profile" defaults "${DOT_TEST_DEFAULTS:-}" || return 0
  defaults_command="$REPLY"
  current=$("$defaults_command" read com.googlecode.iterm2 "Default Bookmark Guid" 2>/dev/null) || current=''
  [[ -z "$current" ]] || ((_iterm2_default_added)) || return 0
  if [[ "$current" != "$_iterm2_default_guid" ]]; then
    "$defaults_command" write com.googlecode.iterm2 "Default Bookmark Guid" \
      -string "$_iterm2_default_guid" || return 1
  fi
  current=$("$defaults_command" read com.googlecode.iterm2 "Default Bookmark Guid") || return 1
  [[ "$current" == "$_iterm2_default_guid" ]]
}

# Main: copy dynamic profile and apply global preferences.
merge() {
  _dot_tool_present iterm2 || return 0
  [[ "$(uname)" == "Darwin" ]] || return 0

  _iterm2_has_profiles || _iterm2_has_defaults || return 0

  dot_hook_log "  iTerm2"

  # Both steps always run: preferences must still apply when a profile copy
  # fails. Either failure fails the hook so `dot update` reports it instead
  # of silently leaving the declared profiles uninstalled.
  local profiles_status=0 defaults_status=0
  _iterm2_default_guid=""
  _iterm2_default_added=0
  _iterm2_profiles || profiles_status=$?
  _iterm2_defaults || defaults_status=$?
  if ((profiles_status != 0)); then
    dot_hook_warn "    warning: iTerm2 dynamic profiles failed"
    return 1
  fi
  if ! _iterm2_select_default; then
    # The profile exists from now on, so the next update does not try again.
    dot_hook_warn "    warning: could not make the new iTerm2 profile the default: select it by hand"
    return 1
  fi
  return "$defaults_status"
}
