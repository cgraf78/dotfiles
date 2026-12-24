# shellcheck shell=bash
# Guard for files that hold managed blocks beside the owner's own settings.
# Shared by the merge hooks and the pre-sync extension that writes SSH aliases.

# Succeed when every managed block in FILE whose marker starts with PREFIX is
# complete, or when there is no FILE. The block stripper drops everything from a
# begin line to the next end line, or to the end of the file, so one lost end
# line would take the owner's text below it along. Call this before a merge or
# strip of a file that also holds the owner's own settings. A lone end line
# cannot cost anything and passes.
#
# The family stripper needs both markers exact: at the start of the line, with
# nothing after them. The single-block stripper finds them anywhere in a line. So
# an exact begin line needs an exact end line, and one with other text, trailing
# blanks or a carriage return around it, which only the second one sees, may have
# an end line of either kind.
_dot_managed_blocks_complete() {
  local file=$1 prefix=$2

  [[ -f $file ]] || return 0
  awk -v prefix="$prefix" '
    {
      start = index($0, prefix)
      if (!start) next
      exact = (start == 1 && / (begin|end)$/)
      $0 = substr($0, start)
      sub(/[ \t\r]+$/, "")
    }
    / begin$/ {
      if (open != "") { bad = 1; exit }
      open = substr($0, 1, length($0) - length(" begin"))
      strict = exact
      next
    }
    / end$/ && open != "" {
      if (open " end" != $0 || (strict && !exact)) { bad = 1; exit }
      open = ""
    }
    END { exit(bad || open != "") }
  ' "$file" && return 0
  dot_hook_warn "    warning: ${file/#"$HOME"/\~} is unreadable or has a \`$prefix\` block without its end line; file left unchanged, repair or delete that block by hand"
  return 1
}
