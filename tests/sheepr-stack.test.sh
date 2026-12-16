#!/usr/bin/env bash
# tests/sheepr-stack.test.sh - stack delivery: add, squash, push, ready, land.
#
# git is real: a bare remote, a clone, and one worktree per task. gh is the
# shared fake (tests/fake-gh), flock the fake flock, and herdr a stub that
# reads `idle` until a prompt is typed, then `working`.
#
# The properties that matter: nothing reaches the remote without --yes;
# tasks stack in the order they were added; a conflict leaves the branch as
# it was and reopens the worker; a squash never changes the tree; a push is
# atomic and leased; land tears down only what merged.

. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
. "$SHEEPR_ROOT/bin/sheepr-status.sh"

begin

if ! command -v jq >/dev/null 2>&1; then
  skip 'jq is not installed'
  finish
fi

use_fake_gh
use_fake_flock

STUB=$(mktemp -d "${TMPDIR:-/tmp}/sheepr-stackstub-XXXXXX")
cat >"$STUB/herdr" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "agent get")
    st=idle; [ -f "$STUB_DIR/working" ] && st=working
    printf '{"result":{"agent":{"agent":"claude","agent_status":"%s"}}}\n' "$st" ;;
  "agent prompt") : >"$STUB_DIR/working"; printf '{"result":{}}\n' ;;
  *) printf '{"result":{}}\n' ;;
esac
EOF
chmod +x "$STUB/herdr"
STUB_DIR=$STUB
PATH="$STUB:$PATH"; HERDR_ENV=1
export STUB_DIR PATH HERDR_ENV
trap 'rm -rf "$STUB"; cleanup_home' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=t@x
G() { git -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

REMOTE="$SHEEPR_HOME/remote.git"
REPO="$SHEEPR_HOME/repo"
G init -q --bare "$REMOTE"
G clone -q "$REMOTE" "$REPO" 2>/dev/null
( cd "$REPO" && printf 'base\n' >a.txt && G add -A && G commit -qm init && G push -q origin main ) >/dev/null 2>&1
REPO=$(cd "$REPO" && pwd -P)

export SHEEPR_GATES="$SHEEPR_HOME/gates"
printf 'g | */repo | test ! -f FAIL-GATE\n' >"$SHEEPR_GATES"

stack() { "$SHEEPR_ROOT/bin/sheepr-stack.sh" "$@" 2>&1; }
remote_has() { git --git-dir="$REMOTE" rev-parse -q --verify "refs/heads/$1" >/dev/null; }

# A done stack task with one commit touching <file>.
mktask() {  # <id> <file> [delivery]
  local id=$1 wt="$SHEEPR_HOME/wt-$1"
  G -C "$REPO" worktree add -q -b "sheepr/$id" "$wt" origin/main >/dev/null 2>&1
  printf '%s\n' "$id" >"$wt/$2"
  G -C "$wt" add -A && G -C "$wt" commit -qm "Add $2 for $id"
  mkdir -p "$SHEEPR_HOME/tasks/$id"
  cat >"$SHEEPR_HOME/tasks/$id/meta" <<EOF
name=sheepr-$id
repo=$REPO
worktree=$wt
branch=sheepr/$id
base=origin/main
delivery=${3:-stack}
EOF
  printf 'done|1||Add %s gate: ok\n' "$2" >"$SHEEPR_HOME/tasks/$id/status"
}
meta() { grep "^$2=" "$SHEEPR_HOME/tasks/$1/meta" | tail -1 | cut -d= -f2-; }

mktask s-one one.txt
mktask s-two two.txt
mktask s-local three.txt local

# --- refusals before anything happens ----------------------------------------

out=$(stack add s-local); rc=$?
is "$rc" '1' 'a task whose delivery is not stack is refused'

printf 'dirty\n' >"$SHEEPR_HOME/wt-s-one/scratch.txt"
out=$(stack add s-one); rc=$?
is "$rc" '1' 'a task with uncommitted changes is refused'
case "$out" in *'uncommitted changes'*) ok 'and the refusal says why' ;; *) fail 'and the refusal says why' "got: $out" ;; esac
rm -f "$SHEEPR_HOME/wt-s-one/scratch.txt"

printf 'working|2||still going\n' >>"$SHEEPR_HOME/tasks/s-two/status"
out=$(stack add s-two); rc=$?
is "$rc" '1' 'a task that is not done is refused'
printf 'done|3||Add two.txt gate: ok\n' >>"$SHEEPR_HOME/tasks/s-two/status"

# --- add without --yes pushes nothing -----------------------------------------

out=$(stack add s-one); rc=$?
is "$rc" '0' 'add without --yes succeeds'
case "$out" in *'GATE-OK g'*) ok 'and runs the gate' ;; *) fail 'and runs the gate' "got: $out" ;; esac
case "$out" in *'Nothing was pushed'*'--yes'*) ok 'and says nothing was pushed' ;; *) fail 'and says nothing was pushed' "got: $out" ;; esac
remote_has sheepr/s-one && fail 'nothing reaches the remote' || ok 'nothing reaches the remote'
is "$(grep -c '' "$FAKE_GH_DIR/calls")" '0' 'and gh is never called'
[ -e "$SHEEPR_HOME/tasks/.stacks" ] && [ -n "$(ls "$SHEEPR_HOME/tasks/.stacks" | grep -v lock)" ] \
  && fail 'no stack is recorded by a dry run' || ok 'no stack is recorded by a dry run'

# --- add --yes, in finish order -------------------------------------------------

gh_answer pr-create 'https://github.com/o/r/pull/11' '' 1
gh_answer pr-create 'https://github.com/o/r/pull/12' '' 2
printf 'issues=181\nissue_title=Fix the login flake\n' >>"$SHEEPR_HOME/tasks/s-one/meta"

out=$(stack add s-one --yes); rc=$?
is "$rc" '0' 'add --yes succeeds'
remote_has sheepr/s-one && ok 'the branch is pushed' || fail 'the branch is pushed' "$out"
is "$(meta s-one pr)" 'https://github.com/o/r/pull/11' 'meta records the pull request'
is "$(meta s-one pr_number)" '11' 'and its number'
is "$(meta s-one stack_pos)" '1' 'and its place in the stack'
is "$(meta s-one pushed_head)" "$(git -C "$REPO" rev-parse sheepr/s-one)" 'and what was pushed'
call=$(grep '^pr create' "$FAKE_GH_DIR/calls")
case "$call" in "pr create --draft --base main --head sheepr/s-one --title Fix the login flake --body-file "*) ok 'the first PR is a draft into main, titled after its issue' ;;
  *) fail 'the first PR is a draft into main, titled after its issue' "got: $call" ;; esac
grep -q '^stack link' "$FAKE_GH_DIR/calls" && fail 'one PR is not linked yet' || ok 'one PR is not linked yet'

# The body file is gone once gh has it, so check the dry run's rendering.
out=$(stack add s-two); rc=$?
case "$out" in *'- Add two.txt for s-two'*'🤖 Generated with'*) ok 'the body lists the commits and ends with the robot line' ;;
  *) fail 'the body lists the commits and ends with the robot line' "got: $out" ;; esac
case "$out" in *'--base sheepr/s-one'*) ok 'the second task stacks onto the first' ;;
  *) fail 'the second task stacks onto the first' "got: $out" ;; esac
G -C "$REPO" merge-base --is-ancestor sheepr/s-one sheepr/s-two && ok 'and its branch is rebased onto it' \
  || fail 'and its branch is rebased onto it'

out=$(stack add s-two --yes); rc=$?
is "$rc" '0' 'the second add --yes succeeds'
call=$(grep '^pr create' "$FAKE_GH_DIR/calls" | tail -1)
case "$call" in *'--base sheepr/s-one --head sheepr/s-two'*) ok 'its PR is into the first branch' ;;
  *) fail 'its PR is into the first branch' "got: $call" ;; esac
is "$(grep '^stack link' "$FAKE_GH_DIR/calls")" 'stack link --remote origin --base main 11 12' \
  'gh stack link gets every PR number, bottom to top'
is "$(meta s-two stack_pos)" '2' 'the second task is second'

out=$(stack add s-two); rc=$?
is "$rc" '1' 'adding a task already in the stack is refused'
: >"$FAKE_GH_DIR/calls"
out=$(stack add s-two --yes); rc=$?
is "$rc" '0' 'add --yes on a stacked task only re-links'
is "$(cat "$FAKE_GH_DIR/calls")" 'stack link --remote origin --base main 11 12' 'and calls nothing but the link'

# --- a conflict reopens the worker ------------------------------------------------

mktask s-clash one.txt
before=$(git -C "$REPO" rev-parse sheepr/s-clash)
out=$(stack add s-clash); rc=$?
is "$rc" '1' 'a rebase conflict refuses the add'
case "$out" in *'conflict on s-clash; reopened it'*) ok 'and says it reopened the worker' ;; *) fail 'and says it reopened the worker' "got: $out" ;; esac
is "$(git -C "$REPO" rev-parse sheepr/s-clash)" "$before" 'the branch is left exactly as it was'
[ -d "$(git -C "$SHEEPR_HOME/wt-s-clash" rev-parse --git-path rebase-merge)" ] && fail 'and no rebase is left in progress' \
  || ok 'and no rebase is left in progress'
is "$(tail -1 "$SHEEPR_HOME/tasks/s-clash/status" | cut -d'|' -f1,3)" 'reopened|reopen-1' 'the worker is reopened'
grep -qF 'git rebase sheepr/s-two' "$SHEEPR_HOME/wt-s-clash/fix-brief.md" && ok 'on a brief that says what to rebase onto' \
  || fail 'on a brief that says what to rebase onto' "$(cat "$SHEEPR_HOME/wt-s-clash/fix-brief.md")"
grep -qF 'Committing this fix' "$SHEEPR_HOME/wt-s-clash/fix-brief.md" && fail 'without the fixup protocol' \
  || ok 'without the fixup protocol'
rm -f "$STUB/working"

# --- a failing gate pushes nothing ------------------------------------------------

mktask s-gate gate.txt
: >"$SHEEPR_HOME/wt-s-gate/FAIL-GATE"; printf '/FAIL-GATE\n' >>"$(git -C "$SHEEPR_HOME/wt-s-gate" rev-parse --git-path info/exclude)"
out=$(stack add s-gate --yes); rc=$?
is "$rc" '1' 'a failing gate refuses the add'
remote_has sheepr/s-gate && fail 'and nothing is pushed' || ok 'and nothing is pushed'

# --- squash, then restack -------------------------------------------------------

wt1="$SHEEPR_HOME/wt-s-one"
target=$(git -C "$wt1" rev-parse HEAD)
printf 'one, fixed\n' >"$wt1/one.txt"
G -C "$wt1" commit -qam "fixup! Add one.txt for s-one"
printf 'done|4||Add one.txt gate: ok\n' >>"$SHEEPR_HOME/tasks/s-one/status"
tree=$(git -C "$wt1" rev-parse 'HEAD^{tree}')
two_before=$(git -C "$REPO" rev-parse sheepr/s-two)

out=$(stack squash s-one); rc=$?
is "$rc" '0' 'squash succeeds'
is "$(git -C "$wt1" rev-parse 'HEAD^{tree}')" "$tree" 'the tree is unchanged'
is "$(git -C "$wt1" log --format=%s origin/main..HEAD)" 'Add one.txt for s-one' 'the fixup is folded into its commit'
G -C "$REPO" merge-base --is-ancestor sheepr/s-one sheepr/s-two && ok 'the task above is restacked onto it' \
  || fail 'the task above is restacked onto it' "$out"
is "$(meta s-two stack_onto)" "$(git -C "$REPO" rev-parse sheepr/s-one)" 'and records what it now sits on'
is "$(git -C "$REPO" log --format=%s sheepr/s-one..sheepr/s-two)" 'Add two.txt for s-two' 'and keeps only its own commit'
[ "$(git --git-dir="$REMOTE" rev-parse sheepr/s-one)" = "$target" ] && ok 'squash pushes nothing' || fail 'squash pushes nothing'

out=$(stack squash s-one); rc=$?
is "$rc" '1' 'squash with no fixup commits is refused'

# --- push -----------------------------------------------------------------------

out=$(stack push all); rc=$?
is "$rc" '0' 'push without --yes succeeds'
case "$out" in *"push --atomic origin --force-with-lease=refs/heads/sheepr/s-one:$target --force-with-lease=refs/heads/sheepr/s-two:$two_before refs/heads/sheepr/s-one:refs/heads/sheepr/s-one refs/heads/sheepr/s-two:refs/heads/sheepr/s-two"*)
  ok 'and prints one atomic push, leased against what was last pushed' ;;
  *) fail 'and prints one atomic push, leased against what was last pushed' "got: $out" ;; esac
is "$(git --git-dir="$REMOTE" rev-parse sheepr/s-one)" "$target" 'and pushes nothing'

out=$(stack push all --yes); rc=$?
is "$rc" '0' 'push --yes succeeds'
is "$(git --git-dir="$REMOTE" rev-parse sheepr/s-one)" "$(git -C "$REPO" rev-parse sheepr/s-one)" 'the remote has the squashed branch'
is "$(meta s-two pushed_head)" "$(git -C "$REPO" rev-parse sheepr/s-two)" 'and pushed_head follows'

out=$(stack push all); rc=$?
case "$out" in *'Nothing to push'*) ok 'an unchanged stack has nothing to push' ;; *) fail 'an unchanged stack has nothing to push' "got: $out" ;; esac

# The remote moves under us: the lease must refuse, and atomically.
OTHER="$SHEEPR_HOME/other"
G clone -q "$REMOTE" "$OTHER" 2>/dev/null
( cd "$OTHER" && G checkout -q sheepr/s-two && printf 'theirs\n' >their.txt && G add -A && G commit -qm theirs && G push -q origin sheepr/s-two ) >/dev/null 2>&1
printf 'one, again\n' >"$wt1/one.txt"; G -C "$wt1" commit -qam 'Another'
G -C "$SHEEPR_HOME/wt-s-two" commit -q --allow-empty -m 'Local'
remote_one=$(git --git-dir="$REMOTE" rev-parse sheepr/s-one)
out=$(stack push all --yes); rc=$?
is "$rc" '1' 'a push the lease rejects is refused'
is "$(git --git-dir="$REMOTE" rev-parse sheepr/s-one)" "$remote_one" 'and the other branch is not pushed either'

# --- ready ------------------------------------------------------------------------

: >"$FAKE_GH_DIR/calls"
out=$(stack ready s-two s-one); rc=$?
is "$rc" '0' 'ready succeeds'
is "$(cat "$FAKE_GH_DIR/calls")" 'pr ready https://github.com/o/r/pull/11
pr ready https://github.com/o/r/pull/12' 'each PR is marked ready, in stack order'

# --- land -----------------------------------------------------------------------

G -C "$wt1" reset -q --hard "$(meta s-one pushed_head)"
flock_doc "$(flock_row "$wt1" sheepr/s-one '.pr = {state: "MERGED", url: "https://github.com/o/r/pull/11", head_matches: true}')" \
          "$(flock_row "$SHEEPR_HOME/wt-s-two" sheepr/s-two '.pr = {state: "OPEN", url: "https://github.com/o/r/pull/12"}')"
out=$(stack land s-two); rc=$?
is "$rc" '1' 'landing a task that is not merged is refused'
[ -d "$SHEEPR_HOME/tasks/s-two" ] && ok 'and it is kept' || fail 'and it is kept'

( cd "$OTHER" && G checkout -q main && printf 'merged\n' >m.txt && G add -A && G commit -qm merged && G push -q origin main ) >/dev/null 2>&1
out=$(stack land all); rc=$?
is "$rc" '0' 'land all succeeds'
[ -d "$SHEEPR_HOME/tasks/s-one" ] && fail 'the merged task is torn down' "$out" || ok 'the merged task is torn down'
[ -d "$SHEEPR_HOME/tasks/s-two" ] && ok 'the open one is kept' || fail 'the open one is kept'
case "$out" in *'s-two is not merged; stopping here'*) ok 'and land says where it stopped' ;; *) fail 'and land says where it stopped' "got: $out" ;; esac
grep -q 'task=s-one' "$SHEEPR_HOME"/tasks/.stacks/repo-* && fail 'the landed task leaves the stack' || ok 'the landed task leaves the stack'
is "$(git -C "$REPO" log -1 --format=%s main)" 'merged' 'the clean checkout on main is pulled'

finish
