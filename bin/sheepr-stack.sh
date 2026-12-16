#!/usr/bin/env bash
# bin/sheepr-stack.sh - deliver `stack` tasks as a stack of draft pull requests.
#
# Usage:
#   sheepr-stack.sh add    <task-id> [--yes]
#   sheepr-stack.sh squash <task-id>
#   sheepr-stack.sh push   <task-id...|all> [--yes]
#   sheepr-stack.sh ready  <task-id...|all>
#   sheepr-stack.sh land   <task-id...|all>
#   sheepr-stack.sh show
#
# Owns: the order of a repository's stack, rebasing each task onto the one
# below it, its pushes, its draft pull requests and their link into one
# GitHub stack, folding fixups in, and landing what merged.
#
# A `stack` worker commits and never pushes. This script does the rest, in
# the task's own worktree. There is one stack per repository, in
# tasks/.stacks/<repo-name>-<cksum>: `repo=`, `remote=`, `base=` (the base
# branch, from meta's base, e.g. origin/main), then `task=<id>` lines,
# bottom to top, in the order they were added. Each task's meta gains
# stack_onto (the commit it was rebased onto), pushed_head, pr, pr_number
# and stack_pos. `all` means every task of the one stack there is.
#
# add     once the task's done has been checked: fetch the base, rebase the
#         task onto the top of the stack (the last task's branch, else
#         <remote>/<base>), and run its gate. Without --yes it then prints
#         the exact push, pull request and link it would make, and stops.
#         With --yes it pushes the branch, opens a draft pull request into
#         the branch below it (title: the issue's, else the first commit's;
#         body: the commits, `Fixes #<n>` per issue, the 🤖 line), adds the
#         task to the stack and runs `gh stack link` with every pull request
#         number, bottom to top. A link that fails keeps the pull request;
#         `add --yes` again re-links.
# squash  after a reopened worker made `fixup!` commits: autosquash them
#         into the task's own commits, check the tree did not change, rerun
#         the gate, then rebase every task above it onto its new branch.
#         Pushes nothing.
# push    one atomic push of every named task whose branch moved since it
#         was last pushed, each with --force-with-lease against the commit
#         this script last pushed (pushed_head). Without --yes it prints the
#         exact command and pushes nothing.
# ready   marks each task's draft pull request ready for review.
# land    after the captain merged: tears down (bin/sheepr-teardown.sh)
#         each named task whose pull request is merged, bottom up; `all`
#         stops at the first that is not. Then pulls the base with
#         --ff-only in the repository's checkout, only if that checkout is
#         on the base branch and clean; otherwise it says why it did not.
# show    the stack, each task's pull request, and whether it is pushed.
#
# A rebase conflict is never resolved here: the rebase is aborted, the
# branch is left as it was, and the owning worker is reopened
# (bin/sheepr-send.sh --reopen --conflict) on a brief saying what to rebase
# onto. The script then exits 1. The supervisor never edits project code.
#
# Refuses:
#   - a task whose delivery is not `stack`, whose fold is not done, whose
#     review is open, whose worker herdr says is working, or whose worktree
#     has uncommitted changes: its branch is not to be rewritten under it.
#   - add: a task already in the stack (except `--yes` to re-link), or whose
#     base differs from the stack's; a base with no remote; a failed fetch
#     or gate. Nothing is pushed after a failure.
#   - squash: a task not in the stack, or with no fixup commits; a tree
#     changed by the squash, or a fixup left over (it targets a commit
#     outside the task). The branch is put back as it was.
#   - push: a task never added; any branch the lease rejects (the remote
#     moved): the push is atomic, so then nothing is pushed.
#   - land: a named task whose pull request is not merged. A teardown
#     refusal stops the landing there.
#   - `all` when there is more than one stack: name the tasks.

set -uo pipefail

# shellcheck source=bin/sheepr-herdr.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-herdr.sh"
# shellcheck source=bin/sheepr-status.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-status.sh"
# shellcheck source=bin/sheepr-flock.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-flock.sh"
# shellcheck source=bin/sheepr-gh.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-gh.sh"

SHEEPR_STACKS="$SHEEPR_TASKS/.stacks"
ROBOT='🤖 Generated with [Claude Code](https://claude.com/claude-code)'

usage() {
  sed -n '3,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

# --- the stack file ---------------------------------------------------------------

stack_file() {  # <repo-path>
  printf '%s/%s-%s' "$SHEEPR_STACKS" "$(basename "$1")" "$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
}

stack_get() {  # <file> <key>
  grep -E "^$2=" "$1" 2>/dev/null | head -1 | cut -d= -f2-
}

stack_tasks() {  # <file>
  grep '^task=' "$1" 2>/dev/null | cut -d= -f2-
}

stack_has() {  # <file> <id>
  grep -qxF "task=$2" "$1" 2>/dev/null
}

# The one stack file there is, for `all`.
only_stack() {
  local f real=()
  for f in "$SHEEPR_STACKS"/*; do
    case "$f" in *.lock) continue ;; esac
    [ -f "$f" ] && real+=("$f")
  done
  [ "${#real[@]}" -gt 0 ] || die "there is no stack"
  [ "${#real[@]}" = 1 ] || die "there are ${#real[@]} stacks; name the tasks instead of all"
  printf '%s' "${real[0]}"
}

# Expand `all`, or check every named task is in one and the same stack, in
# stack order. Prints "<file>" on the first line, then the ids.
resolve_ids() {  # <id...|all>
  local file='' id f
  if [ "$1" = all ]; then
    [ $# = 1 ] || die "all stands alone"
    file=$(only_stack) || exit 1
    printf '%s\n' "$file"
    stack_tasks "$file"
    return 0
  fi
  for id in "$@"; do
    sheepr_validate_id "$id"
    sheepr_task_exists "$id" || die "no such task: $id"
    f=$(stack_file "$(meta "$id" repo)")
    stack_has "$f" "$id" || die "$id is not in a stack; run sheepr-stack.sh add $id first"
    [ -z "$file" ] || [ "$file" = "$f" ] || die "$id is in another repository's stack"
    file=$f
  done
  printf '%s\n' "$file"
  # Stack order, whatever order they were named in.
  stack_tasks "$file" | while read -r id; do
    for f in "$@"; do [ "$f" != "$id" ] || printf '%s\n' "$id"; done
  done
  return 0
}

lock_stack() {  # <file>
  mkdir -p "$SHEEPR_STACKS"
  sheepr_lock_acquire "$1.lock" || die "another sheepr-stack.sh is working on this stack"
  LOCKED=$1.lock
  trap 'sheepr_lock_release "$LOCKED"' EXIT
}

# --- a task ---------------------------------------------------------------------

meta() {  # <id> <key>; dies when absent
  local v
  v=$(sheepr_meta_get "$1" "$2") || die "task $1 has no recorded $2"
  [ -n "$v" ] || die "task $1 has no recorded $2"
  printf '%s' "$v"
}

# Split meta's base into REMOTE and BASE_BRANCH. origin/main -> origin, main.
split_base() {  # <id>
  local base repo
  base=$(meta "$1" base)
  repo=$(meta "$1" repo)
  REMOTE=${base%%/*}
  BASE_BRANCH=${base#*/}
  [ "$REMOTE" != "$base" ] && git -C "$repo" remote | grep -qxF "$REMOTE" \
    || die "refusing to stack $1: its base '$base' is not on a remote, so there is nothing to push to"
}

# The checks every command that rewrites or pushes a branch makes.
check_task() {  # <id>
  local id=$1 fold wt
  sheepr_validate_id "$id"
  sheepr_task_exists "$id" || die "no such task: $id"
  [ "$(meta "$id" delivery)" = stack ] || die "refusing: $id has delivery '$(meta "$id" delivery)', not stack"
  fold=$(sheepr_status_fold "$id")
  [ "${fold%%|*}" = done ] || die "refusing: $id's fold is '${fold%%|*}', not done"
  sheepr_review_open "$id" && die "refusing: a review is open on $id; collect or abandon it first"
  [ "$(sheepr_agent_state "$(sheepr_meta_get "$id" name || printf 'sheepr-%s' "$id")")" = working ] \
    && die "refusing: herdr says $id's worker is working"
  wt=$(meta "$id" worktree)
  [ -d "$wt" ] || die "refusing: $id's worktree is gone: $wt"
  [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] \
    || die "refusing: $id's worktree has uncommitted changes"
}

# Abort a failed rebase in <id>'s worktree and reopen its worker on a brief
# that says how to redo it. Exits 1.
conflict() {  # <id> <what> <command>
  local id=$1 what=$2 cmd=$3 wt dir n brief
  wt=$(meta "$id" worktree)
  git -C "$wt" rebase --abort >/dev/null 2>&1
  dir=$(sheepr_task_dir "$id")
  n=$(( $(find "$dir" -maxdepth 1 -name 'conflict-*.md' | grep -c '') + 1 ))
  brief="$dir/conflict-$n.md"
  cat >"$brief" <<EOF
Resolve a rebase conflict in this stack task

sheepr could not $what without conflicts, so it aborted the rebase and left
this branch exactly as it was.

1. In this worktree, run: $cmd
2. Resolve each conflict so both sides keep their intent. The other side is
   work already in the stack below this task: do not undo it.
3. Run \`git rebase --continue\` until the rebase finishes. Do not push.
4. Run the gate again, then write done with the final commit subject and
   \`gate: ok\`.
EOF
  if bash "$SHEEPR_ROOT/bin/sheepr-send.sh" "$id" --reopen "$brief" --conflict; then
    die "conflict on $id; reopened it to resolve ($brief)"
  fi
  die "conflict on $id; the reopen is recorded but was not delivered: see above ($brief)"
}

# Run <id>'s gate. Prints its verdict. Dies on a failure.
gate() {  # <id>
  local out rc
  out=$(bash "$SHEEPR_ROOT/bin/sheepr-gate.sh" "$1" run 2>&1); rc=$?
  case "$rc" in
    0) printf '  gate      %s\n' "$out" ;;
    3) printf '  gate      none configured\n' ;;
    *) printf '%s\n' "$out" >&2; die "the gate failed for $1; nothing was pushed" ;;
  esac
}

# --- add ------------------------------------------------------------------------

cmd_add() {
  local id='' yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes) yes=1 ;;
      -*) die "unknown argument: $1" ;;
      *) [ -z "$id" ] || die "unexpected argument: $1"; id=$1 ;;
    esac
    shift
  done
  [ -n "$id" ] || usage
  check_task "$id"
  split_base "$id"

  local repo wt branch file
  repo=$(meta "$id" repo); wt=$(meta "$id" worktree); branch=$(meta "$id" branch)
  file=$(stack_file "$repo")
  lock_stack "$file"

  if [ -f "$file" ]; then
    [ "$(stack_get "$file" base)" = "$BASE_BRANCH" ] && [ "$(stack_get "$file" remote)" = "$REMOTE" ] \
      || die "refusing to add $id: its base is $REMOTE/$BASE_BRANCH, the stack's is $(stack_get "$file" remote)/$(stack_get "$file" base); there is one stack per repository"
  fi

  if stack_has "$file" "$id"; then
    [ "$yes" = 1 ] && [ -n "$(sheepr_meta_get "$id" pr 2>/dev/null)" ] \
      || die "refusing to add $id: it is already in the stack"
    link_stack "$file"
    return $?
  fi

  git -C "$repo" fetch -q "$REMOTE" "$BASE_BRANCH" 2>/dev/null \
    || die "refusing to add $id: could not fetch $BASE_BRANCH from $REMOTE"

  local below tip_ref tip_branch onto
  below=$(stack_tasks "$file" | tail -1)
  if [ -n "$below" ]; then
    tip_branch=$(meta "$below" branch); tip_ref=refs/heads/$tip_branch
  else
    tip_branch=$BASE_BRANCH; tip_ref=refs/remotes/$REMOTE/$BASE_BRANCH
  fi
  onto=$(git -C "$repo" rev-parse --verify -q "$tip_ref^{commit}") || die "could not resolve $tip_ref"

  printf 'stack add %s onto %s\n' "$id" "$tip_branch"
  if ! git -C "$wt" merge-base --is-ancestor "$onto" HEAD 2>/dev/null; then
    git -C "$wt" rebase -q "$onto" >/dev/null 2>&1 \
      || conflict "$id" "rebase $branch onto $tip_branch" "git rebase $tip_branch"
    printf '  rebased   onto %s (%s)\n' "$tip_branch" "${onto:0:7}"
  else
    printf '  rebased   already on %s\n' "$tip_branch"
  fi
  sheepr_meta_set "$id" stack_onto "$onto"
  gate "$id"

  local title body issues n subjects
  title=$(sheepr_meta_get "$id" issue_title 2>/dev/null) || title=''
  [ -n "$title" ] || title=$(git -C "$wt" log --reverse --format=%s "$onto..HEAD" | head -1)
  [ -n "$title" ] || die "refusing to add $id: it has no commit of its own on top of $tip_branch"
  subjects=$(git -C "$wt" log --reverse --format='- %s' "$onto..HEAD")
  issues=$(sheepr_meta_get "$id" issues 2>/dev/null) || issues=''
  body="$subjects"$'\n'
  if [ -n "$issues" ]; then
    body+=$'\n'
    for n in ${issues//,/ }; do body+="Fixes #$n"$'\n'; done
  fi
  body+=$'\n'"$ROBOT"

  if [ "$yes" = 0 ]; then
    printf '\nWould run, with --yes:\n'
    printf '  git -C %s push -u %s %s\n' "$wt" "$REMOTE" "$branch"
    printf '  gh pr create --draft --base %s --head %s --title %q\n' "$tip_branch" "$branch" "$title"
    printf '  gh stack link --remote %s --base %s <every pull request in the stack, bottom to top>\n' "$REMOTE" "$BASE_BRANCH"
    printf '\nBody:\n%s\n' "$body" | sed 's/^/  /'
    printf '\nNothing was pushed. Run again with --yes to do exactly this.\n'
    return 0
  fi

  sheepr_gh_require
  git -C "$wt" push -q -u "$REMOTE" "$branch" 2>&1 || die "could not push $branch to $REMOTE; nothing else was done"
  sheepr_meta_set "$id" pushed_head "$(git -C "$wt" rev-parse HEAD)"
  printf '  pushed    %s\n' "$branch"

  local url bodyf
  url=$(sheepr_meta_get "$id" pr 2>/dev/null) || url=''
  if [ -z "$url" ]; then
    bodyf=$(mktemp "${TMPDIR:-/tmp}/sheepr-pr-XXXXXX") || die "could not write the PR body"
    printf '%s\n' "$body" >"$bodyf"
    url=$(sheepr_gh_pr_create "$wt" "$tip_branch" "$branch" "$title" "$bodyf"); local rc=$?
    rm -f "$bodyf"
    [ "$rc" = 0 ] || die "pushed $branch, but gh could not open its pull request: $url"
    url=$(printf '%s\n' "$url" | grep -oE 'https://[^[:space:]]+/pull/[0-9]+' | tail -1)
    [ -n "$url" ] || die "pushed $branch, but gh printed no pull request URL"
    sheepr_meta_set "$id" pr "$url"
    sheepr_meta_set "$id" pr_number "${url##*/}"
  fi
  printf '  pr        %s (draft, into %s)\n' "$url" "$tip_branch"

  if [ ! -f "$file" ]; then
    printf 'repo=%s\nremote=%s\nbase=%s\n' "$repo" "$REMOTE" "$BASE_BRANCH" >"$file"
  fi
  printf 'task=%s\n' "$id" >>"$file"
  sheepr_meta_set "$id" stack_pos "$(stack_tasks "$file" | grep -c '')"
  link_stack "$file"
}

# Link every pull request of the stack into one GitHub stack, bottom to top.
link_stack() {  # <file>
  local file=$1 id nums=() wt=''
  while read -r id; do
    [ -n "$id" ] || continue
    nums+=("$(meta "$id" pr_number)")
    wt=$(meta "$id" worktree)
  done < <(stack_tasks "$file")
  if [ "${#nums[@]}" -lt 2 ]; then
    printf '  stack     %s pull request; nothing to link yet\n' "${#nums[@]}"
    return 0
  fi
  local out
  out=$(sheepr_gh_stack_link "$wt" "$(stack_get "$file" remote)" "$(stack_get "$file" base)" "${nums[@]}") \
    || die "the pull request is open, but gh stack link failed (run add --yes again to re-link): $(printf '%s' "$out" | head -3)"
  printf '  stack     linked %s\n' "${nums[*]}"
}

# --- squash ---------------------------------------------------------------------

cmd_squash() {
  [ $# = 1 ] || usage
  local id=$1
  check_task "$id"
  local repo wt branch file onto old tree fixups
  repo=$(meta "$id" repo); wt=$(meta "$id" worktree); branch=$(meta "$id" branch)
  file=$(stack_file "$repo")
  stack_has "$file" "$id" || die "refusing to squash $id: it is not in a stack"
  lock_stack "$file"
  onto=$(meta "$id" stack_onto)

  fixups=$(git -C "$wt" log --format=%s "$onto..HEAD" | grep -c '^fixup! ')
  [ "$fixups" -gt 0 ] || die "refusing to squash $id: it has no fixup! commits"
  old=$(git -C "$wt" rev-parse HEAD); tree=$(git -C "$wt" rev-parse 'HEAD^{tree}')

  GIT_SEQUENCE_EDITOR=: GIT_EDITOR=: git -C "$wt" rebase -q -i --autosquash "$onto" >/dev/null 2>&1 \
    || conflict "$id" "autosquash the fixups of $branch" "git rebase -i --autosquash $onto"
  if [ "$(git -C "$wt" rev-parse 'HEAD^{tree}')" != "$tree" ]; then
    git -C "$wt" reset -q --hard "$old"
    die "refusing to squash $id: the squash changed the tree; $branch is back at ${old:0:7}"
  fi
  if git -C "$wt" log --format=%s "$onto..HEAD" | grep -q '^fixup! '; then
    git -C "$wt" reset -q --hard "$old"
    die "refusing to squash $id: a fixup targets a commit outside this task; $branch is back at ${old:0:7}"
  fi
  printf 'squashed %s fixup(s) in %s\n' "$fixups" "$id"
  gate "$id"

  # Every task above it moves onto its new branch, in order.
  local above prev=$branch t new oldonto
  above=$(stack_tasks "$file" | sed -n "/^$id\$/,\$p" | tail -n +2)
  for t in $above; do
    check_task "$t"
    oldonto=$(meta "$t" stack_onto)
    new=$(git -C "$repo" rev-parse "refs/heads/$prev")
    if [ "$oldonto" != "$new" ]; then
      git -C "$(meta "$t" worktree)" rebase -q --onto "$new" "$oldonto" >/dev/null 2>&1 \
        || conflict "$t" "restack $(meta "$t" branch) onto $prev" "git rebase --onto $prev $oldonto"
      sheepr_meta_set "$t" stack_onto "$new"
      printf 'restacked %s onto %s\n' "$t" "$prev"
    fi
    prev=$(meta "$t" branch)
  done
  printf 'Nothing was pushed. See the push with: sheepr-stack.sh push all\n'
}

# --- push -----------------------------------------------------------------------

cmd_push() {
  local yes=0 args=()
  while [ $# -gt 0 ]; do
    case "$1" in --yes) yes=1 ;; -*) die "unknown argument: $1" ;; *) args+=("$1") ;; esac
    shift
  done
  [ "${#args[@]}" -gt 0 ] || usage
  local resolved file ids id
  resolved=$(resolve_ids "${args[@]}") || exit 1
  file=$(printf '%s\n' "$resolved" | head -1)
  ids=$(printf '%s\n' "$resolved" | tail -n +2)
  lock_stack "$file"

  local repo remote leases=() refs=() moved=() b head ph
  repo=$(stack_get "$file" repo); remote=$(stack_get "$file" remote)
  for id in $ids; do
    check_task "$id"
    b=$(meta "$id" branch)
    ph=$(sheepr_meta_get "$id" pushed_head 2>/dev/null) || ph=''
    [ -n "$ph" ] || die "refusing to push $id: it was never added (sheepr-stack.sh add $id --yes)"
    head=$(git -C "$repo" rev-parse "refs/heads/$b")
    if [ "$head" = "$ph" ]; then
      printf '  unchanged %s\n' "$id"
      continue
    fi
    leases+=("--force-with-lease=refs/heads/$b:$ph")
    refs+=("refs/heads/$b:refs/heads/$b")
    moved+=("$id")
  done
  if [ "${#moved[@]}" = 0 ]; then
    printf 'Nothing to push: every branch is as it was last pushed.\n'
    return 0
  fi

  printf 'Push (atomic: all or nothing):\n'
  printf '  git -C %s push --atomic %s' "$repo" "$remote"
  printf ' %s' "${leases[@]}" "${refs[@]}"
  printf '\n'
  if [ "$yes" = 0 ]; then
    printf '\nNothing was pushed. Run again with --yes to push exactly this.\n'
    return 0
  fi
  git -C "$repo" push -q --atomic "$remote" "${leases[@]}" "${refs[@]}" 2>&1 \
    || die "the push was refused; nothing was pushed (the remote may have moved: compare before pushing again)"
  for id in "${moved[@]}"; do
    sheepr_meta_set "$id" pushed_head "$(git -C "$repo" rev-parse "refs/heads/$(meta "$id" branch)")"
    printf '  pushed    %s\n' "$id"
  done
}

# --- ready ----------------------------------------------------------------------

cmd_ready() {
  [ $# -gt 0 ] || usage
  local resolved ids id url out
  resolved=$(resolve_ids "$@") || exit 1
  ids=$(printf '%s\n' "$resolved" | tail -n +2)
  sheepr_gh_require
  for id in $ids; do
    url=$(meta "$id" pr)
    out=$(sheepr_gh_pr_ready "$url") || die "gh could not mark $url ready: $(printf '%s' "$out" | head -1)"
    printf '  ready     %s %s\n' "$id" "$url"
  done
}

# --- land -----------------------------------------------------------------------

cmd_land() {
  [ $# -gt 0 ] || usage
  local all=0
  [ "$1" = all ] && all=1
  local resolved file ids id repo remote base json row state landed=0
  resolved=$(resolve_ids "$@") || exit 1
  file=$(printf '%s\n' "$resolved" | head -1)
  ids=$(printf '%s\n' "$resolved" | tail -n +2)
  repo=$(stack_get "$file" repo); remote=$(stack_get "$file" remote); base=$(stack_get "$file" base)

  sheepr_flock_require
  json=$(sheepr_flock_status "$repo") || die "flock could not read $repo, so no merge can be proved"
  for id in $ids; do
    row=$(sheepr_flock_row "$json" "$(meta "$id" worktree)") || row=''
    state=$(printf '%s' "$row" | jq -r '.pr.state // ""' 2>/dev/null)
    if [ "$state" != MERGED ]; then
      [ "$all" = 1 ] && { printf '  waiting   %s is not merged; stopping here\n' "$id"; break; }
      die "refusing to land $id: its pull request is ${state:-not found}, not merged"
    fi
    bash "$SHEEPR_ROOT/bin/sheepr-teardown.sh" "$id" \
      || die "teardown refused $id; landing stopped there"
    landed=$((landed + 1))
  done
  if [ -f "$file" ] && [ -z "$(stack_tasks "$file")" ]; then
    rm -f "$file"
    printf '  stack     empty, removed\n'
  fi
  [ "$landed" -gt 0 ] || return 0

  local cur
  cur=$(git -C "$repo" symbolic-ref --short -q HEAD) || cur=''
  if [ "$cur" != "$base" ]; then
    printf 'not pulling: %s is on %s, not %s\n' "$repo" "${cur:-a detached HEAD}" "$base"
  elif [ -n "$(git -C "$repo" status --porcelain 2>/dev/null)" ]; then
    printf 'not pulling: %s has uncommitted changes\n' "$repo"
  elif git -C "$repo" pull -q --ff-only "$remote" "$base" 2>&1; then
    printf 'pulled %s into %s\n' "$base" "$repo"
  else
    printf 'not pulled: %s cannot fast-forward to %s/%s\n' "$repo" "$remote" "$base"
  fi
}

# --- show -----------------------------------------------------------------------

cmd_show() {
  local f id pos ph head b
  shopt -s nullglob
  for f in "$SHEEPR_STACKS"/*; do
    case "$f" in *.lock) continue ;; esac
    printf '%s (%s/%s)\n' "$(stack_get "$f" repo)" "$(stack_get "$f" remote)" "$(stack_get "$f" base)"
    pos=0
    for id in $(stack_tasks "$f"); do
      pos=$((pos + 1))
      b=$(sheepr_meta_get "$id" branch 2>/dev/null) || b='?'
      ph=$(sheepr_meta_get "$id" pushed_head 2>/dev/null) || ph=''
      head=$(git -C "$(stack_get "$f" repo)" rev-parse -q --verify "refs/heads/$b" 2>/dev/null) || head=''
      printf '  %d. %-25s %-40s %s\n' "$pos" "$id" "$(sheepr_meta_get "$id" pr 2>/dev/null || printf 'no PR')" \
        "$([ -n "$ph" ] && [ "$ph" = "$head" ] && echo pushed || echo 'not pushed')"
    done
  done
  shopt -u nullglob
}

# --- main -----------------------------------------------------------------------

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  [ $# -ge 1 ] || usage
  sheepr_require_tools git jq
  CMD=$1; shift
  case "$CMD" in
    add) cmd_add "$@" ;;
    squash) cmd_squash "$@" ;;
    push) cmd_push "$@" ;;
    ready) cmd_ready "$@" ;;
    land) cmd_land "$@" ;;
    show) [ $# = 0 ] || usage; cmd_show ;;
    *) usage ;;
  esac
fi
