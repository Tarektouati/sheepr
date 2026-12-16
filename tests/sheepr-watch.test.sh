#!/usr/bin/env bash
# tests/sheepr-watch.test.sh - the decision ladder.
#
# herdr is stubbed by overriding sheepr_agent_state after sourcing, so the
# ladder is tested without a live fleet. The two properties that matter:
# a herdr `idle` never by itself means stopped, and nothing wakes twice for
# the same signature.

. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
. "$SHEEPR_ROOT/bin/sheepr-watch.sh"

begin

STUB_STATE=idle
# shellcheck disable=SC2317
sheepr_agent_state() { printf '%s' "$STUB_STATE"; }

mktask() {  # <id> <worktree-has-writes:yes|no>
  local id=$1 writes=${2:-no}
  local dir="$SHEEPR_HOME/tasks/$id"
  mkdir -p "$dir" "$dir/wt"
  cat >"$dir/meta" <<EOF
name=sheepr-$id
label=sheepr-$id
worktree=$dir/wt
workspace=w1
pane=w1:p1
EOF
  : >"$dir/status"
  [ "$writes" = yes ] && : >"$dir/wt/touched"
  printf '%s' "$dir"
}

verdict() {  # <id> -> "<signature>" or "" when not actionable
  local out
  out=$(inspect_task "$1") || { printf ''; return 0; }
  printf '%s' "${out%%	*}"
}

reason_of() {  # <id>
  local out
  out=$(inspect_task "$1") || { printf ''; return 0; }
  printf '%s' "${out#*	}"
}

# --- status log drives the verdict -----------------------------------------

d=$(mktask t-q)
printf 'working|1||started\nquestion|2|pick|a or b?\n' >"$d/status"
STUB_STATE=working
is "$(verdict t-q)" 'q:pick:a or b?' 'a question wakes even when herdr says working'
is "$(reason_of t-q)" 'question: t-q - pick: a or b?' 'the reason names the key and the text'

d=$(mktask t-d)
printf 'done|2||https://example.com/pr/1\n' >"$d/status"
is "$(verdict t-d)" 'd:https://example.com/pr/1' 'done wakes'

d=$(mktask t-f)
printf 'failed|2||could not reproduce\n' >"$d/status"
is "$(verdict t-f)" 'f:could not reproduce' 'failed wakes'

# --- herdr state ------------------------------------------------------------

mktask t-blocked >/dev/null
STUB_STATE=blocked
is "$(verdict t-blocked)" 'agent:blocked' 'a blocked agent wakes'

mktask t-working >/dev/null
STUB_STATE=working
is "$(verdict t-working)" '' 'a working agent is not actionable'

# --- idle proves nothing ----------------------------------------------------

d=$(mktask t-idle)
STUB_STATE=idle
is "$(verdict t-idle)" '' 'first idle pass opens a quiet window rather than waking'
[ -f "$d/.quiet-since" ] && ok 'the quiet window marker was created' \
  || fail 'the quiet window marker was created'

is "$(verdict t-idle)" '' 'a young quiet window does not wake'

# Age the window past the stall bound.
SHEEPR_STALL=1
touch -t 200001010000 "$d/.quiet-since"
sig=$(verdict t-idle)
case "$sig" in
  stalled:*) ok 'an idle agent with no writes and no status wakes as stalled' ;;
  *) fail 'an idle agent with no writes and no status wakes as stalled' "got: $sig" ;;
esac

# Same task, but a file in the worktree is newer than the quiet marker.
d=$(mktask t-idle-writes)
STUB_STATE=idle
verdict t-idle-writes >/dev/null          # opens the window
touch -t 200001010000 "$d/.quiet-since"   # age it
touch "$d/wt/touched"                     # a write after the window opened
is "$(verdict t-idle-writes)" '' \
  'file writes in the worktree defer the stall even though herdr says idle'
[ -f "$d/.quiet-since" ] || ok 'the quiet window is reset by write evidence'

# A growing status log is also evidence.
d=$(mktask t-idle-grows)
STUB_STATE=idle
verdict t-idle-grows >/dev/null
touch -t 200001010000 "$d/.quiet-since"
printf 'working|9||still here\n' >>"$d/status"
is "$(verdict t-idle-grows)" '' 'a growing status log defers the stall'

SHEEPR_STALL=240

# --- suppression ------------------------------------------------------------

STUB_STATE=idle

# pass_once walks every task, so drive it against a home with one task only.
ISOLATED=$(mktemp -d "${TMPDIR:-/tmp}/sheepr-iso-XXXXXX")
OLD_HOME=$SHEEPR_HOME
SHEEPR_HOME=$ISOLATED; SHEEPR_TASKS="$ISOLATED/tasks"; SHEEPR_WAKES="$SHEEPR_TASKS/.wakes"
TRIAGE="$SHEEPR_TASKS/.watch-triage.log"
mkdir -p "$SHEEPR_TASKS"
d=$(mktask solo)
printf 'question|2|k|pick one\n' >"$d/status"

out1=$(pass_once); rc1=$?
out2=$(pass_once); rc2=$?
is "$rc1" '0' 'the first pass is actionable'
is "$out1" 'question: solo - k: pick one' 'the first pass prints the reason'
is "$rc2" '1' 'the second pass absorbs the unchanged signature'
is "$out2" '' 'the absorbed pass prints nothing'
is "$(grep -c '' "$SHEEPR_WAKES")" '1' 'exactly one row reached the wake queue'

# A second question raised while the first is still open must NOT wake: the
# fold still reports the oldest open question, so the signature is unchanged
# and the captain is not asked the same thing twice.
printf 'question|3|k2|and another?\n' >>"$d/status"
out3=$(pass_once); rc3=$?
is "$rc3" '1' 'a second question is absorbed while the first is still open'
is "$(grep -c '' "$SHEEPR_WAKES")" '1' 'the wake queue did not grow'

# Answering the first surfaces the second.
printf 'resolved|4|k|\n' >>"$d/status"
out4=$(pass_once); rc4=$?
is "$rc4" '0' 'resolving the first question surfaces the second'
is "$out4" 'question: solo - k2: and another?' 'the second question is reported with its own key'
is "$(grep -c '' "$SHEEPR_WAKES")" '2' 'the wake queue grew to two rows'

# Resolving everything returns the task to silence.
printf 'resolved|5|k2|\n' >>"$d/status"
STUB_STATE=working
out5=$(pass_once); rc5=$?
is "$rc5" '1' 'a task with nothing open and a working agent is silent'

# Finding a wake records nothing; only delivering it does.
printf 'question|6|k3|third?\n' >>"$d/status"
before=$(cat "$d/.woke")
found=$(find_wake); rcf=$?
is "$rcf" '0' 'find_wake reports the new question'
is "$found" "solo	q:k3:third?	question: solo - k3: third?" 'find_wake names the task, signature and reason'
is "$(cat "$d/.woke")" "$before" 'find_wake leaves .woke alone'
is "$(grep -c '' "$SHEEPR_WAKES")" '2' 'find_wake leaves the wake queue alone'

rm -rf "$ISOLATED"
SHEEPR_HOME=$OLD_HOME; SHEEPR_TASKS="$SHEEPR_HOME/tasks"; SHEEPR_WAKES="$SHEEPR_TASKS/.wakes"
TRIAGE="$SHEEPR_TASKS/.watch-triage.log"

# --- TERM stops the watcher, and the lock goes with it ----------------------
#
# The loop only exists in a subprocess, so this is the one test that runs the
# script rather than a function. herdr is stubbed on PATH: it always answers
# `working`, so the fleet below is never actionable and the loop keeps polling
# until it is signalled.

if ! command -v jq >/dev/null 2>&1; then
  skip 'jq is not installed, so the watch loop cannot start'
else
  STUB=$(mktemp -d "${TMPDIR:-/tmp}/sheepr-stub-XXXXXX")
  cat >"$STUB/herdr" <<'STUB_EOF'
#!/bin/sh
printf '{"result":{"agent":{"agent_status":"working"}}}\n'
STUB_EOF
  chmod +x "$STUB/herdr"

  TERM_HOME=$(mktemp -d "${TMPDIR:-/tmp}/sheepr-term-XXXXXX")
  mkdir -p "$TERM_HOME/tasks/t-term"
  printf 'name=sheepr-t-term\nlabel=sheepr-t-term\n' >"$TERM_HOME/tasks/t-term/meta"
  : >"$TERM_HOME/tasks/t-term/status"
  LOCK="$TERM_HOME/tasks/.watch.lock"

  PATH="$STUB:$PATH" HERDR_ENV=1 SHEEPR_HOME="$TERM_HOME" SHEEPR_POLL=1 \
    bash "$SHEEPR_ROOT/bin/sheepr-watch.sh" >/dev/null 2>&1 &
  wpid=$!

  waited=0
  while [ ! -d "$LOCK" ] && [ "$waited" -lt 10 ]; do sleep 1; waited=$((waited + 1)); done
  if [ -d "$LOCK" ]; then ok 'the watcher holds the lock while it polls'
  else fail 'the watcher holds the lock while it polls' 'no lock appeared in ten seconds'; fi

  kill -TERM "$wpid" 2>/dev/null
  waited=0
  while kill -0 "$wpid" 2>/dev/null && [ "$waited" -lt 10 ]; do sleep 1; waited=$((waited + 1)); done

  if kill -0 "$wpid" 2>/dev/null; then
    fail 'a watcher sent TERM exits' 'it was still polling ten seconds later'
    kill -9 "$wpid" 2>/dev/null
    wait "$wpid" 2>/dev/null
  else
    wait "$wpid"
    is "$?" '143' 'a watcher sent TERM exits, and exits as terminated'
  fi

  if [ -d "$LOCK" ]; then fail 'the lock is gone once the watcher has stopped' 'the lock is still there'
  else ok 'the lock is gone once the watcher has stopped'; fi

  rm -rf "$STUB" "$TERM_HOME"
fi

# --- the plan phase ------------------------------------------------------------
#
# A worker in its plan phase that commits or changes anything wakes once per
# HEAD; plan.md and brief.md are excluded and do not count; an approved plan
# is no longer checked.

GIT="git -c user.email=t@x -c user.name=test -c commit.gpgsign=false -c init.defaultBranch=main"
d=$(mktask t-plan)
rm -rf "$d/wt"
( $GIT init -q -b main "$d/wt" && cd "$d/wt" && printf 'x\n' >a.txt && $GIT add -A && $GIT commit -qm init ) >/dev/null 2>&1
printf '/brief.md\n/plan.md\n' >>"$d/wt/.git/info/exclude"
printf 'plan=1\nspawn_head=%s\n' "$(git -C "$d/wt" rev-parse HEAD)" >>"$d/meta"
printf 'working|1||reading\n' >"$d/status"
STUB_STATE=working
: >"$d/wt/plan.md"; : >"$d/wt/brief.md"
is "$(verdict t-plan)" '' 'a worker writing only plan.md is not a violation'

printf 'y\n' >"$d/wt/new.txt"
is "$(verdict t-plan)" "pv:$(git -C "$d/wt" rev-parse HEAD)" 'an untracked file during the plan phase wakes'
case "$(reason_of t-plan)" in 'blocked: t-plan - plan-violation: 0 commit(s), 1 change(s)'*) ok 'and the reason counts it' ;;
  *) fail 'and the reason counts it' "got: $(reason_of t-plan)" ;; esac
commit_wake t-plan "$(verdict t-plan)" x
is "$(verdict t-plan)" '' 'a violation already woken for is not woken again'

( cd "$d/wt" && $GIT add new.txt && $GIT commit -qm early ) >/dev/null 2>&1
is "$(verdict t-plan)" "pv:$(git -C "$d/wt" rev-parse HEAD)" 'a commit during the plan phase wakes again'

printf 'question|2|plan|plan ready in ./plan.md\n' >>"$d/status"
commit_wake t-plan "$(verdict t-plan)" x
is "$(verdict t-plan)" 'q:plan:plan ready in ./plan.md' 'once the violation is woken, the plan question still wakes'

printf 'plan_approved=5\n' >>"$d/meta"
printf 'resolved|3|plan|approved\nworking|4||building\n' >>"$d/status"
is "$(verdict t-plan)" '' 'an approved plan is no longer checked'

# --- CI ---------------------------------------------------------------------------
#
# After a pr or stack task's done has woken, its PR's CI wakes once per head
# and failing job; pending is quiet; nothing is read before the done wakes.

SHEEPR_CI_POLL=0
CI_ANSWER=''
# inspect_task runs in a subshell, so the calls are counted in a file.
CI_CALLS="$SHEEPR_HOME/ci-calls"
: >"$CI_CALLS"
# shellcheck disable=SC2317
task_ci() { printf '%s\n' "$1" >>"$CI_CALLS"; printf '%s\n' "$CI_ANSWER"; [ -n "$CI_ANSWER" ]; }

d=$(mktask t-ci)
printf 'delivery=pr\n' >>"$d/meta"
printf 'done|5||PR is up https://github.com/o/r/pull/9 gate: ok\n' >"$d/status"
CI_ANSWER=$'passed\tabc1234567'
is "$(verdict t-ci)" 'd:PR is up https://github.com/o/r/pull/9 gate: ok' 'the done wakes first'
is "$(grep -c '' "$CI_CALLS")" '0' 'and CI is not read before it has woken'
commit_wake t-ci "d:PR is up https://github.com/o/r/pull/9 gate: ok" x

CI_ANSWER=$'pending\tabc1234567'
is "$(verdict t-ci)" '' 'pending CI is quiet'
is "$(grep '^pr=' "$d/meta")" 'pr=https://github.com/o/r/pull/9' 'a pr task records the PR from its done line'

CI_ANSWER=$'passed\tabc1234567'
is "$(verdict t-ci)" 'ci:abc1234567:passed' 'passing CI wakes'
is "$(reason_of t-ci)" 'ci-passed: t-ci abc1234' 'with the short head'
commit_wake t-ci ci:abc1234567:passed x
is "$(verdict t-ci)" '' 'and only once for that head'

CI_ANSWER=$'failed\tdef0000000\tgo test\thttps://github.com/o/r/actions/runs/77/job/88\t77'
is "$(verdict t-ci)" 'ci:def0000000:failed:https://github.com/o/r/actions/runs/77/job/88' 'a new head re-arms it, and a failure wakes'
is "$(reason_of t-ci)" 'ci-failed: t-ci go test https://github.com/o/r/actions/runs/77/job/88' 'naming the check and its link'
is "$(grep '^ci_run=' "$d/meta")" 'ci_run=77' 'and recording the run'
commit_wake t-ci "$(verdict t-ci)" x
printf 'question|6|k|unrelated?\nresolved|7|k|fine\ndone|8||PR is up https://github.com/o/r/pull/9 gate: ok\n' >>"$d/status"
printf 'd:PR is up https://github.com/o/r/pull/9 gate: ok' >"$d/.done-woke"
printf 'q:k:unrelated?' >"$d/.woke"
is "$(verdict t-ci)" '' 'a failure already woken does not come round again after another wake'

CI_ANSWER=$'starved\tdef0000000\tbuild\thttps://github.com/o/r/actions/runs/78/job/90\t78'
case "$(reason_of t-ci)" in *' runner-starved') ok 'a rerun that is starved wakes again, marked runner-starved' ;;
  *) fail 'a rerun that is starved wakes again, marked runner-starved' "got: $(reason_of t-ci)" ;; esac

CI_ANSWER=''
is "$(verdict t-ci)" '' 'CI gh cannot read is quiet'

SHEEPR_CI_POLL=3600
calls=$(grep -c '' "$CI_CALLS")
CI_ANSWER=$'passed\tfff0000000'
is "$(verdict t-ci)" '' 'CI is read at most once per poll interval'
is "$(grep -c '' "$CI_CALLS")" "$calls" 'and gh is not called inside it'
SHEEPR_CI_POLL=0

d=$(mktask t-ci-local)
printf 'delivery=local\npr=https://github.com/o/r/pull/3\n' >>"$d/meta"
printf 'done|5||committed\n' >"$d/status"
printf 'd:committed' >"$d/.done-woke"
calls=$(grep -c '' "$CI_CALLS")
is "$(verdict t-ci-local)" '' 'a local task is never polled'
is "$(grep -c '' "$CI_CALLS")" "$calls" 'and CI is not read for it'

finish
