#!/usr/bin/env bash
# tests/sheepr-gate.test.sh - the gates table, and running a gate.
#
# The properties that matter: the first matching rule wins; a command keeps
# its pipes and its `#`; no match is not an error; a broken table is
# refused; and a run reports pass or fail from the worktree, never guessing.

. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

begin

GATES="$SHEEPR_HOME/gates"
export SHEEPR_GATES="$GATES"
gate() { "$SHEEPR_ROOT/bin/sheepr-gate.sh" "$@" 2>&1; }

GIT="git -c user.email=t@x -c user.name=test -c commit.gpgsign=false -c init.defaultBranch=main"
REPO="$SHEEPR_HOME/made"
mkdir -p "$REPO"
( cd "$REPO" && $GIT init -q -b main && printf 'x\n' >a.txt && $GIT add -A && $GIT commit -qm init ) >/dev/null 2>&1
REPO=$(cd "$REPO" && pwd)

cat >"$GATES" <<'G'
# name | repo-glob | command
   # an indented comment
go-made | */made | printf 'a|b\n' | tr '|' '-' # keep me
later   | */made | echo never
other   | */other | echo other
G

out=$(gate --repo "$REPO"); rc=$?
is "$rc" '0' 'a matching repository has a gate'
is "$out" "go-made	printf 'a|b\\n' | tr '|' '-' # keep me" \
  'the first match wins, and the command keeps its pipes and its #'

mkdir -p "$SHEEPR_HOME/nowhere"
out=$(gate --repo "$SHEEPR_HOME/nowhere"); rc=$?
is "$rc" '3' 'a repository that matches no rule exits 3'
case "$out" in *'no gate configured for'*) ok 'and says no gate is configured' ;;
  *) fail 'and says no gate is configured' "got: $out" ;; esac

for bad in 'only | two' 'bad name! | * | true' 'n |  | true' 'n | * |   '; do
  printf '%s\n' "$bad" >"$GATES"
  out=$(gate --repo "$REPO"); rc=$?
  is "$rc" '1' "a malformed line is refused: '$bad'"
done

rm -f "$GATES"
out=$(gate --repo "$REPO"); rc=$?
is "$rc" '3' 'no gates file means no gate, not a refusal'

# --- run ---------------------------------------------------------------------------

mktask() {  # <id>
  mkdir -p "$SHEEPR_HOME/tasks/$1"
  printf 'repo=%s\nworktree=%s\n' "$REPO" "$REPO" >"$SHEEPR_HOME/tasks/$1/meta"
}
mktask g1
head=$(git -C "$REPO" rev-parse HEAD)

printf 'ok | */made | test -f a.txt && echo fine\n' >"$GATES"
out=$(gate g1 run); rc=$?
is "$rc" '0' 'a passing gate exits 0'
is "$out" 'GATE-OK ok' 'and prints GATE-OK with its name'
is "$(grep '^gate_ok=' "$SHEEPR_HOME/tasks/g1/meta")" "gate_ok=$head" 'and records the commit it passed on'
is "$(cat "$SHEEPR_HOME/tasks/g1/gate.log")" 'fine' 'the full output is kept in gate.log'

printf 'bad | */made | for i in 1 2 3; do echo line$i; done; exit 7\n' >"$GATES"
out=$(SHEEPR_GATE_TAIL=2 gate g1 run); rc=$?
is "$rc" '1' 'a failing gate exits 1'
is "$out" "GATE-FAILED bad exit 7
line2
line3" 'and prints GATE-FAILED, the exit code and the tail'
is "$(grep '^gate_ok=' "$SHEEPR_HOME/tasks/g1/meta")" 'gate_ok=' 'and clears gate_ok'

printf 'slow | */made | sleep 5\n' >"$GATES"
out=$(SHEEPR_GATE_TIMEOUT=1 gate g1 run); rc=$?
is "$rc" '1' 'a gate past its timeout fails'
case "$out" in 'GATE-FAILED slow timed out after 1s'*) ok 'and says it timed out' ;;
  *) fail 'and says it timed out' "got: $out" ;; esac

rm -f "$GATES"
out=$(gate g1 run); rc=$?
is "$rc" '3' 'running with no gate configured exits 3'

printf 'ok | */made | true\n' >"$GATES"
printf 'repo=%s\nworktree=%s\n' "$REPO" "$SHEEPR_HOME/gone" >"$SHEEPR_HOME/tasks/g1/meta"
out=$(gate g1 run); rc=$?
is "$rc" '1' 'running for a task whose worktree is gone is refused'

finish
