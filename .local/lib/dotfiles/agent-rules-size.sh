# shellcheck shell=bash
# Measure the always-loaded agent rules as all layers together render them.
#
# One repository sees only its own share of the rules, so a change can look
# small there and still carry the whole text past its budget. This renders the
# candidate with the last fetched main of every other layer, through the real
# provider but into a private folder, so nothing that an agent reads changes.
#
# It never fetches: a commit hook calls it, and must not wait for a network.

_ARS_WORK=''
_ARS_STATE='' # the user's XDG state folder
_ARS_GIT_VARS=''
_ARS_MAIN=refs/remotes/origin/main # in full, because a branch may have the short name
_ARS_NAMES=()                      # layers in link order, base first
declare -A _ARS_GIT_DIR=()         # layer -> Git directory; empty without one
declare -A _ARS_CHECKOUT=()        # layer -> its installed checkout
declare -A _ARS_CANDIDATE=()       # layer -> folder with the candidate's rules
declare -A _ARS_ORIGIN=()          # layer -> where the measured rules come from
_ARS_MISSING=()                    # overlays that have an allowance but no checkout
_ARS_NOTES=()

_ars_usage() {
  cat <<'USAGE'
Usage: agent-rules-size [WORKTREE...]
       agent-rules-size --staged

Render the always-loaded agent rules from each WORKTREE (of the base
repository or an overlay, several for a change that spans them), together with
the last fetched origin/main of every other installed overlay. Print the
total, what each layer adds, and the distance to the warning and to the
budget. Without a WORKTREE, measure origin/main alone.

--staged measures what the current repository is about to commit, in short unless
the total is above the budget. In any other repository it measures nothing.

Nothing is fetched or installed. An overlay that this machine lacks counts
with a fixed allowance.

Exit status: 0 up to the warning, 1 above it, 2 above the budget, 3 when the
rules cannot be measured.
USAGE
}

_ars_fail() {
  printf 'agent-rules-size: %s\n' "$1" >&2
  exit 3
}

# Git without the variables by which a hook names its own repository. They would
# redirect a command for another one.
_ars_plain_git() (
  # shellcheck disable=SC2086 # a list of plain variable names
  unset $_ARS_GIT_VARS
  git "$@"
)

# Git for one layer's own repository. The root directory is outside every
# checkout, so Git never narrows a command to the caller's folder.
_ars_git() {
  local git_dir=$1
  shift
  _ars_plain_git -C / --git-dir="$git_dir" "$@"
}

# Print the last two parts of a hosted remote URL, in lowercase. They name the
# repository whatever the protocol or SSH alias.
_ars_repo_name() {
  local url=${1%/} repo
  url=${url%.git}
  url=${url//://}
  repo=${url##*/}
  url=${url%/*}
  printf '%s/%s\n' "${url##*/}" "$repo" | tr '[:upper:]' '[:lower:]'
}

# Where a layer keeps its rules. Only files below home/ of an overlay are linked.
_ars_prefix() {
  REPLY=.config/agent-rules
  [[ $1 == base ]] || REPLY=home/$REPLY
}

# Fill the layers from the links that Dot manages, so that exactly the overlays
# count that this machine has active, from wherever their files come. The
# descriptors give the order.
_ars_load_layers() {
  local conf name root links
  local -A roots=() described=()

  [[ -d $HOME/.dotfiles ]] || _ars_fail "no base repository at $HOME/.dotfiles"
  links=$_ARS_STATE/dot/overlay-links
  _ARS_NAMES=(base)
  _ARS_GIT_DIR[base]=$HOME/.dotfiles
  _ARS_CHECKOUT[base]=$HOME
  if [[ -e $links || -L $links ]]; then
    [[ -f $links ]] || _ars_fail "cannot read $links"
    # An overlay without Git has absolute targets, PATH/home/LINK.
    awk -F '\t' '$2 != "" && !seen[$2]++ {
      tail = "/home/" $1
      root = ""
      if (substr($3, 1, 1) == "/") root = substr($3, 1, length($3) - length(tail))
      printf "%s\t%s\n", $2, root
    }' "$links" >"$_ARS_WORK/active" || _ars_fail "cannot read $links"
    while IFS=$'\t' read -r name root; do
      roots[$name]=${root:-$HOME/.dotfiles-$name}
    done <"$_ARS_WORK/active"
  fi
  for conf in "$HOME"/.config/dot/overlays.d/*.conf; do
    [[ -f $conf ]] || continue
    name=${conf##*/}
    name=${name%.conf}
    name=${name%.local}
    name=${name#"${name%%[!0-9]*}"}
    name=${name#-}
    [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || _ars_fail "odd name of an overlay descriptor: $conf"
    [[ -z ${described[$name]+x} ]] || _ars_fail "two descriptors name the $name overlay"
    described[$name]=1
    root=${roots[$name]:-}
    if [[ -z $root ]]; then
      _dot_agent_rules_overlay_allowance_bytes "$name"
      ((REPLY == 0)) || _ARS_MISSING+=("$name")
      continue
    fi
    [[ -d $root/home ]] || _ars_fail "the $name overlay is active, but $root is not there"
    _ARS_NAMES+=("$name")
    _ARS_CHECKOUT[$name]=$root
    _ARS_GIT_DIR[$name]=''
    [[ $root != "$HOME/.dotfiles-$name" || ! -e $root/.git ]] ||
      _ARS_GIT_DIR[$name]=$(_ars_plain_git -C "$root" rev-parse --absolute-git-dir) ||
      _ars_fail "cannot read the repository at $root"
  done
  for name in "${!roots[@]}"; do
    [[ -n ${described[$name]+x} ]] || _ars_fail "the $name overlay is active but has no descriptor; run dot update"
  done
}

# Set REPLY to the layer that a repository belongs to, or return 1. A linked
# worktree shares the layer's Git directory; a clone names it, or the
# repository it came from, as its origin.
#
# Args: $1 = common Git directory, $2 = URL of origin
_ars_layer_of() {
  local common=$1 origin=$2 name git_dir url
  for name in "${_ARS_NAMES[@]}"; do
    git_dir=${_ARS_GIT_DIR[$name]}
    [[ -n $git_dir ]] || continue
    REPLY=$name
    [[ ! $common -ef $git_dir ]] || return 0
    [[ -n $origin ]] || continue
    if [[ -d $origin ]]; then
      [[ ! $origin -ef $git_dir && ! $origin -ef $git_dir/.. ]] || return 0
      continue
    fi
    url=$(_ars_git "$git_dir" config --get remote.origin.url) || continue
    [[ $(_ars_repo_name "$url") != "$(_ars_repo_name "$origin")" ]] || return 0
  done
  return 1
}

# Say so when main has rule changes that a candidate lacks: the total is then
# not what landing would give.
#
# Args: $1 = layer, $2 = the candidate's Git directory
_ars_note_behind() {
  local layer=$1 git_dir=$2 main base prefix
  main=$(_ars_git "${_ARS_GIT_DIR[$layer]}" rev-parse -q --verify "$_ARS_MAIN^{commit}") || return 0
  ! _ars_git "$git_dir" merge-base --is-ancestor "$main" HEAD 2>/dev/null || return 0
  _ars_prefix "$layer"
  prefix=$REPLY
  if base=$(_ars_git "$git_dir" merge-base "$main" HEAD 2>/dev/null) &&
    [[ $(_ars_git "$git_dir" rev-parse -q --verify "$base:$prefix") == "$(_ars_git "$git_dir" rev-parse -q --verify "$main:$prefix")" ]]; then
    return 0
  fi
  _ARS_NOTES+=("$layer: main has newer rule changes than this branch; rebase, then measure again")
}

# Copy files from a repository's index to folder $1. The list comes from standard
# input, and the other arguments are the Git command. A file that the worktree
# hides, because an overlay's link has its place or the checkout is sparse, needs
# an option that older versions of Git lack.
_ars_copy_index() {
  local into=$1 hidden=$2
  local -a option=()
  shift 2
  ((hidden == 0)) || option=(--ignore-skip-worktree-bits)
  "$@" checkout-index "${option[@]+"${option[@]}"}" -z --stdin --prefix="$into/"
}

# Split a repository's tracked rules into those that its worktree has, in FILE
# tracked, and those that it hides, in FILE hidden.
_ars_list_tracked() {
  local prefix=$1 entry
  shift
  : >"$_ARS_WORK/tracked" && : >"$_ARS_WORK/hidden" || return 1
  "$@" ls-files -t -z -- "$prefix" |
    while IFS= read -r -d '' entry; do
      case $entry in
        'S '*) printf '%s\0' "${entry#??}" >>"$_ARS_WORK/hidden" || return 1 ;;
        *) printf '%s\0' "${entry#??}" >>"$_ARS_WORK/tracked" || return 1 ;;
      esac
    done
}

# Copy the rules that the current repository is about to commit. Git passes a
# hook the index through its environment, so this is plain `git`. Return 1 when
# the repository is no layer.
_ars_load_staged() {
  local common origin git_dir top layer file

  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  git_dir=$(git rev-parse --absolute-git-dir) || _ars_fail 'cannot read this repository'
  origin=$(git config --get remote.origin.url) || origin=''
  _ars_layer_of "$common" "$origin" || return 1
  layer=$REPLY
  top=$(git rev-parse --show-toplevel) || _ars_fail 'cannot read this repository'
  [[ $PWD -ef $top ]] || cd "$top" || _ars_fail "cannot enter $top"
  _ars_prefix "$layer"
  _ars_list_tracked "$REPLY" git || _ars_fail 'cannot read the staged rules'
  _ars_copy_index "$_ARS_WORK/staged" 0 git <"$_ARS_WORK/tracked" ||
    _ars_fail 'cannot read the staged rules'
  [[ ! -s $_ARS_WORK/hidden ]] ||
    _ars_copy_index "$_ARS_WORK/staged" 1 git <"$_ARS_WORK/hidden" ||
    _ars_fail 'cannot read the staged rules'
  # The index also names files that are only marked for adding. They are not in
  # this commit, and the worktree has them as new. Unlike `git diff`, this does
  # not write the index.
  git diff-files --name-only --diff-filter=A -z -- "$REPLY" |
    while IFS= read -r -d '' file; do
      rm -f "$_ARS_WORK/staged/$file"
    done || _ars_fail 'cannot read the staged rules'
  _ARS_CANDIDATE[$layer]=$_ARS_WORK/staged/$REPLY
  _ars_refuse_links "$layer" "${_ARS_CANDIDATE[$layer]}"
  _ARS_ORIGIN[$layer]='this commit'
  _ARS_STAGED_LAYER=$layer
  _ARS_STAGED_GIT_DIR=$git_dir
}

# Copy the files of a NUL-separated list below folder $1, links as links. Not
# every tar can read such a list. Neighbors share one process.
_ars_copy_files() {
  local into=$1 file folder=''
  local -a group=()
  while IFS= read -r -d '' file; do
    if [[ ${file%/*} != "$folder" ]]; then
      _ars_copy_group "$into/$folder" "${group[@]+"${group[@]}"}" || return 1
      folder=${file%/*}
      group=()
    fi
    group+=("$file")
  done
  _ars_copy_group "$into/$folder" "${group[@]+"${group[@]}"}"
}

_ars_copy_group() {
  (($# > 1)) || return 0
  mkdir -p "$1" && cp -P "${@:2}" "$1/"
}

# Copy the rules of a worktree, new files included. A base checkout at HOME
# also holds the links of its overlays; those are not its own rules.
_ars_load_worktree() {
  local tree=$1 common origin git_dir layer file prefix
  local -a repo

  [[ -d $tree ]] || _ars_fail "no such worktree: $tree"
  tree=$(cd -- "$tree" && pwd -P) || _ars_fail "cannot enter $1"
  repo=(_ars_plain_git -C "$tree")
  [[ ! $tree -ef $HOME ]] || repo+=(--git-dir="$HOME/.dotfiles" --work-tree="$HOME")
  common=$("${repo[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
    _ars_fail "not a Git worktree: $tree"
  git_dir=$("${repo[@]}" rev-parse --absolute-git-dir) || _ars_fail "cannot read $tree"
  origin=$("${repo[@]}" config --get remote.origin.url) || origin=''
  _ars_layer_of "$common" "$origin" ||
    _ars_fail "$tree belongs to neither the base repository nor an installed overlay"
  layer=$REPLY
  [[ -z ${_ARS_CANDIDATE[$layer]+x} ]] || _ars_fail "two worktrees of $layer; name one"
  tree=$("${repo[@]}" rev-parse --show-toplevel) || _ars_fail "cannot read $tree"
  _ars_prefix "$layer"
  prefix=$REPLY
  _ARS_CANDIDATE[$layer]=$_ARS_WORK/candidate-$layer/$prefix
  _ARS_ORIGIN[$layer]=$tree
  mkdir -p "${_ARS_CANDIDATE[$layer]}" || _ars_fail 'cannot write its private folder'
  (
    cd "$tree" || exit
    repo[2]=$tree
    _ars_list_tracked "$prefix" "${repo[@]}" &&
      "${repo[@]}" ls-files -z -o --exclude-standard -- "$prefix" >"$_ARS_WORK/untracked" || exit
    {
      while IFS= read -r -d '' file; do
        # A tracked file may be deleted.
        [[ ! -e $file && ! -L $file ]] || printf '%s\0' "$file"
      done <"$_ARS_WORK/tracked"
      while IFS= read -r -d '' file; do
        # At HOME these are the links of the overlays.
        [[ -L $file && $tree -ef $HOME ]] || printf '%s\0' "$file"
      done <"$_ARS_WORK/untracked"
    } >"$_ARS_WORK/files" || exit
    [[ ! -s $_ARS_WORK/hidden ]] ||
      _ars_copy_index "$_ARS_WORK/candidate-$layer" 1 "${repo[@]}" <"$_ARS_WORK/hidden" || exit
    [[ ! -s $_ARS_WORK/files ]] ||
      _ars_copy_files "$_ARS_WORK/candidate-$layer" <"$_ARS_WORK/files"
  ) || _ars_fail "cannot copy the rules of $tree"
  _ars_refuse_links "$layer" "${_ARS_CANDIDATE[$layer]}"
  _ars_note_behind "$layer" "$git_dir"
}

# A link would count or not by who reads it, and a later layer's copy would be
# written through it. No layer has one among its rules.
_ars_refuse_links() {
  local link
  [[ -d $2 ]] || return 0
  link=$(find "$2" -type l) || _ars_fail 'cannot read its private folder'
  [[ -z $link ]] || _ars_fail "$1 has a link among its rules: ${link%%$'\n'*}"
}

# Copy the last fetched main of a layer. Sets its origin unless a candidate has
# already taken that place.
_ars_load_main() {
  local layer=$1 into=$_ARS_WORK/main/$1 git_dir=${_ARS_GIT_DIR[$1]} about prefix found
  mkdir -p "$into" || _ars_fail 'cannot write its private folder'
  _ars_prefix "$layer"
  prefix=$REPLY
  if [[ -z $git_dir ]]; then
    about='local folder'
    [[ ! -d ${_ARS_CHECKOUT[$layer]}/$prefix ]] ||
      cp -R "${_ARS_CHECKOUT[$layer]}/$prefix/." "$into/" ||
      _ars_fail "cannot copy the rules of $layer"
  else
    about=$(_ars_git "$git_dir" log -1 --format='main %h, %cr' "$_ARS_MAIN" -- 2>/dev/null) ||
      _ars_fail "$layer has no origin/main; fetch it first"
    found=$(_ars_git "$git_dir" ls-tree --full-tree "$_ARS_MAIN" -- "$prefix") ||
      _ars_fail "cannot read the rules of $layer"
    if [[ -n $found ]]; then
      _ars_git "$git_dir" archive "$_ARS_MAIN:$prefix" | tar -xf - -C "$into" ||
        _ars_fail "cannot read the rules of $layer"
    fi
  fi
  _ars_refuse_links "$layer" "$into"
  [[ -n ${_ARS_ORIGIN[$layer]+x} ]] || _ARS_ORIGIN[$layer]=$about
}

# Print the sources below a merged rule tree in the order that the agent-rules
# merge hook gives the provider: of a `.replace` group only the last file
# counts.
_ars_rule_files() (
  export LC_ALL=C
  shopt -s nullglob
  cd "$1/rules.d" 2>/dev/null || exit 0
  for group in [0-9][0-9][0-9]-*.replace; do
    files=("$group"/*.md)
    ((${#files[@]} == 0)) || printf '%s\n' "${files[${#files[@]} - 1]}"
  done >"$_ARS_WORK/groups"
  printf '%s\n' [0-9][0-9][0-9]-*.md | sort - "$_ARS_WORK/groups" | sed '/^$/d'
)

_ars_playbook_files() {
  [[ -d $1/playbooks.d ]] || return 0
  (cd "$1/playbooks.d" && find . -type f -name '*.md') | sed 's#^\./##' | LC_ALL=C sort
}

# Render a merged rule tree to FILE as the live targets would read, and set
# REPLY to its bytes.
#
# Args: $1 = merged tree, $2 = FILE
_ars_render() {
  local tree=$1 out=$2 run=$2.run text live file status=0
  mkdir -p "$run/home" || _ars_fail 'cannot write its private folder'
  _ars_rule_files "$tree" >"$run/rules" || _ars_fail 'cannot list the rules'
  _ars_playbook_files "$tree" >"$run/playbooks" || _ars_fail 'cannot list the playbooks'
  {
    # The provider finds a parent's reference by the name of this folder.
    printf 'version\tagent-rules-sync-manifest-v1\nrule-root\t%s\nplaybook-root\t%s\n' \
      "$tree/rules.d" "$tree/playbooks.d"
    while IFS= read -r file; do
      printf 'rule\t%s\n' "$tree/rules.d/$file"
    done <"$run/rules"
    while IFS= read -r file; do
      printf 'playbook\t%s\t%s\n' "$file" "$tree/playbooks.d/$file"
    done <"$run/playbooks"
    printf 'target-file\t%s\n' "$out"
  } >"$run/manifest.tsv" || _ars_fail 'cannot write its private folder'
  # `render` changes nothing. Versions without it refuse it as wrong usage. They
  # have to publish into the private folder, and because they clean up after the
  # state folder they are given, they must never see the real one.
  env HOME="$run/home" XDG_STATE_HOME="$run/state" \
    agent-rules-sync render --manifest "$run/manifest.tsv" >"$out" 2>"$run/err" </dev/null ||
    status=$?
  if ((status == 2)); then
    status=0
    rm -f "$out" || _ars_fail 'cannot write its private folder'
    env HOME="$run/home" XDG_STATE_HOME="$run/state" \
      agent-rules-sync --manifest "$run/manifest.tsv" >/dev/null 2>"$run/err" </dev/null ||
      status=$?
  fi
  ((status == 0)) ||
    _ars_fail "the rules do not render: $(sed -n 1p "$run/err")"
  # The text names its manifest, and the live path has another length.
  live=$_ARS_STATE/dot/agent-rules-sync-manifest-v1.tsv
  text=$(cat "$out" && printf x) || _ars_fail 'the provider wrote no rules'
  text=${text%x}
  text=${text//"$run/manifest.tsv"/"$live"}
  printf '%s' "$text" >"$out" || _ars_fail 'cannot write its private folder'
  REPLY=$(wc -c <"$out") || _ars_fail 'cannot count the rules'
  REPLY=${REPLY//[[:space:]]/}
  [[ $REPLY =~ ^[1-9][0-9]*$ ]] || _ars_fail 'cannot count the rules'
}

# Add a layer to a merged tree. A later layer's file wins, as its link does.
_ars_merge() {
  [[ ! -d $1 ]] || cp -R "$1/." "$2/" || _ars_fail 'cannot write its private folder'
}

# Merge main of every layer into one tree, with the candidates on top where the
# second argument says so, and render it once.
_ars_total() {
  local tree=$_ARS_WORK/$1 with_candidates=$2 layer
  mkdir -p "$tree"
  for layer in "${_ARS_NAMES[@]}"; do
    if ((with_candidates)) && [[ -n ${_ARS_CANDIDATE[$layer]+x} ]]; then
      _ars_merge "${_ARS_CANDIDATE[$layer]}" "$tree"
    else
      _ars_merge "$_ARS_WORK/main/$layer" "$tree"
    fi
  done
  _ars_render "$tree" "$_ARS_WORK/$1.md"
}

# Print what each layer adds, in link order. The shares add up to the total.
_ars_print_layers() {
  local tree=$_ARS_WORK/layers layer before=0 size source
  mkdir -p "$tree"
  for layer in "${_ARS_NAMES[@]}"; do
    source=${_ARS_CANDIDATE[$layer]-$_ARS_WORK/main/$layer}
    [[ -d $source/rules.d || -d $source/playbooks.d ]] || continue
    _ars_merge "$source" "$tree"
    _ars_render "$tree" "$_ARS_WORK/layer-$layer.md"
    size=$((REPLY - before))
    before=$REPLY
    printf '  %-10s %6d  %s\n' "$layer" "$size" "${_ARS_ORIGIN[$layer]}"
    _ars_check_allowance "$layer" "$size"
  done
  for layer in "${_ARS_MISSING[@]+"${_ARS_MISSING[@]}"}"; do
    _dot_agent_rules_overlay_allowance_bytes "$layer"
    printf '  %-10s %6d  not on this machine, fixed allowance\n' "$layer" "$REPLY"
  done
}

# An allowance that is too small would hide growth on every machine without
# the overlay. Only a machine that has it can tell.
_ars_check_allowance() {
  _dot_agent_rules_overlay_allowance_bytes "$1"
  ((REPLY == 0 || $2 <= REPLY)) ||
    _ARS_NOTES+=("$1 adds $2 bytes, more than its allowance of $REPLY; raise it in agent-rules-budget.sh")
}

# Print "BYTES<TAB>NAME" for each always-loaded part of a measured tree: the
# rule files, and the index lines by their playbook. The provider drops a rule's
# ID with the blank line after it, puts the index in the marker's place and one
# blank line between two files.
_ars_parts() {
  local tree=$_ARS_WORK/$1 file
  while IFS= read -r file; do
    LC_ALL=C awk -v name="rules.d/$file" '
      /^<!-- agent-rule-id: .* -->$/ { id = 1; next }
      id && /^$/ { id = 0; next }
      { id = 0 }
      !/^<!-- agent-rules-sync-playbook-index -->$/ { size += length($0) + 1 }
      END { printf "%d\t%s\n", size + 1, name }' "$tree/rules.d/$file"
  done <"$_ARS_WORK/$1.md.run/rules"
  LC_ALL=C awk '/^- .*: `[^`]+\.md`$/ {
    route = $0
    sub(/^.*: `/, "", route)
    sub(/`$/, "", route)
    printf "%d\tindex line of playbooks.d/%s\n", length($0) + 1, route
  }' "$_ARS_WORK/$1.md"
}

# Print "NAME<TAB>LAYER" for every source of a measured part. A later layer's
# file replaces an earlier one of the same name.
_ars_owners() {
  local layer source
  for layer in "${_ARS_NAMES[@]}"; do
    source=${_ARS_CANDIDATE[$layer]-$_ARS_WORK/main/$layer}
    [[ -d $source ]] || continue
    (cd "$source" && find . -type f -name '*.md') |
      awk -v layer="$layer" '{ print substr($0, 3) "\t" layer }'
  done
}

# Print "BYTES<TAB>NAME" lines, the largest first, with the repository to edit.
# Args: $1 = how many
_ars_print_parts() {
  sort -rn | sed -n "1,$1p" | awk -F '\t' '
    NR == FNR { owner[$1] = $2; next }
    { file = $2; sub(/^index line of /, "", file)
      printf "%8d  %-9s %s\n", $1, owner[file], $2 }' "$_ARS_WORK/owners" -
}

# Say what to take out first, and where: what this change itself adds, then the
# largest parts of the whole text. A commit that only comes near the budget gets
# no more than the first.
#
# Args: $1 = 1 for the short form
_ars_print_advice() {
  local changed
  _ars_owners >"$_ARS_WORK/owners"
  _ars_parts total >"$_ARS_WORK/parts"
  if ((${#_ARS_CANDIDATE[@]} > 0)); then
    _ars_parts main-total >"$_ARS_WORK/parts-main"
    changed=$(awk -F '\t' 'NR == FNR { old[$2] = $1; next }
      $1 > old[$2] { printf "%d\t%s\n", $1 - old[$2], $2 }' \
      "$_ARS_WORK/parts-main" "$_ARS_WORK/parts" | _ars_print_parts 5)
    [[ -z $changed ]] || printf '  Added against main:\n%s\n' "$changed"
  fi
  (($1 == 0)) || return 0
  cat <<'ADVICE'
  Take out first:
  1. New text: shorten it, or move what only some tasks need to a playbook.
  2. An index line, when a core rule or a listed playbook already sends agents
     to that playbook: name that text's ID in the playbook, below its trigger,
     as `<!-- agent-rule-parent: ID -->`. The longest lines:
ADVICE
  _ars_print_largest 'index line of '
  cat <<'ADVICE'
  3. Other always-loaded detail that only some tasks need. The largest files:
ADVICE
  _ars_print_largest 'rules.d/'
}

_ars_print_largest() {
  awk -F '\t' -v kind="$1" 'index($2, kind) == 1' "$_ARS_WORK/parts" | _ars_print_parts 3
}

_ars_stop() {
  rm -rf "$_ARS_WORK"
  trap - EXIT "$1"
  kill -s "$1" "$$"
}

agent_rules_size_main() {
  local staged=0 status=0 layer total before='' change='' budget warn place verdict missing=''
  local _ARS_STAGED_LAYER='' _ARS_STAGED_GIT_DIR=''
  local -a trees=()

  # Most failures here would otherwise only make the total smaller.
  set -o pipefail
  # A partial clone would fetch what it lacks, and a commit wait for it.
  export GIT_NO_LAZY_FETCH=1
  unset CDPATH

  case ${1:-} in
    -h | --help)
      _ars_usage
      return 0
      ;;
    --staged)
      staged=1
      (($# == 1)) || _ars_fail '--staged takes no worktree'
      ;;
    -*) _ars_fail "unknown option: $1" ;;
    *) trees=("$@") ;;
  esac

  # shellcheck source=merge-hooks.d/lib/agent-rules-budget.sh
  . "${BASH_SOURCE[0]%/*}/merge-hooks.d/lib/agent-rules-budget.sh" ||
    _ars_fail 'cannot load the budget'
  _dot_agent_rules_budget_bytes
  budget=$REPLY
  _dot_agent_rules_budget_warn_bytes
  warn=$REPLY

  [[ ${HOME:-} == /* ]] || _ars_fail 'HOME is not set'
  case ${XDG_STATE_HOME:-} in
    /*) _ARS_STATE=$XDG_STATE_HOME ;;
    *) _ARS_STATE=$HOME/.local/state ;;
  esac
  _ARS_WORK=$(mktemp -d "${TMPDIR:-/tmp}/agent-rules-size.XXXXXX") ||
    _ars_fail 'cannot make a private folder'
  trap 'rm -rf "$_ARS_WORK"' EXIT
  # End by the signal itself: a hook's shell goes on after an ordinary exit.
  trap '_ars_stop INT' INT
  trap '_ars_stop HUP' HUP
  trap '_ars_stop TERM' TERM

  ((staged == 0)) || [[ -d $HOME/.dotfiles ]] || return 0
  _ARS_GIT_VARS=$(git rev-parse --local-env-vars) || _ars_fail 'Git does not run'
  _ars_load_layers
  if ((staged)); then
    _ars_load_staged || return 0
  fi
  command -v agent-rules-sync >/dev/null 2>&1 || _ars_fail 'agent-rules-sync is not installed'

  ((staged == 0)) || _ars_note_behind "$_ARS_STAGED_LAYER" "$_ARS_STAGED_GIT_DIR"
  for layer in "${trees[@]+"${trees[@]}"}"; do
    _ars_load_worktree "$layer"
  done
  for layer in "${_ARS_NAMES[@]}"; do
    _ars_load_main "$layer"
  done

  _ars_total total 1
  total=$REPLY
  if ((${#_ARS_CANDIDATE[@]} > 0)); then
    _ars_total main-total 0
    before=$REPLY
    printf -v change ', %+d against main' "$((total - before))"
  fi
  for layer in "${_ARS_MISSING[@]+"${_ARS_MISSING[@]}"}"; do
    _dot_agent_rules_overlay_allowance_bytes "$layer"
    total=$((total + REPLY))
    missing+=", with $REPLY for the missing $layer overlay"
  done

  if ((total > budget)); then
    status=2
    verdict="WARNING: $((total - budget)) above the budget of $budget"
  elif ((total > warn)); then
    status=1
    verdict="WARNING: $((total - warn)) above the warning at $warn, $((budget - total)) left to the budget of $budget"
  else
    verdict="$((warn - total)) left to the warning at $warn, $((budget - total)) to the budget of $budget"
  fi
  place='always-loaded agent rules'
  printf '%s: %d bytes%s%s\n  %s\n' "$place" "$total" "$change" "$missing" "$verdict"
  ((staged && status < 2)) || _ars_print_layers
  ((status == 0)) || _ars_print_advice "$((staged && status == 1))"
  for layer in "${_ARS_NOTES[@]+"${_ARS_NOTES[@]}"}"; do
    printf '  note: %s\n' "$layer"
  done
  if ((status > 0)); then
    printf '  How: ~/.config/agent-rules/playbooks.d/agent-rules/maintenance.md\n'
    ((staged == 0)) || printf '  This only informs and does not stop the commit.\n'
  fi
  return "$status"
}
