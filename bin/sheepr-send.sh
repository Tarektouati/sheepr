#!/usr/bin/env bash
# bin/sheepr-send.sh - answer a worker.
#
# Usage:
#   sheepr-send.sh <task-id> <text> [--resolve <key>]
#   sheepr-send.sh <task-id> --keys <key> [<key>...]
#   sheepr-send.sh <task-id> --budget <tokens>
#   sheepr-send.sh <task-id> --reopen <fix-brief> [--conflict]
#   sheepr-send.sh <task-id> --approve-plan
#   sheepr-send.sh <task-id> --revise-plan <text>
#   sheepr-send.sh <task-id> --reviewer <text> | --keys <key>... | --budget <tokens>
#
# Owns: delivering the supervisor's reply to a running worker, closing the
# question or blocker that reply answers, raising a task's budget, and
# reopening a finished task on a fix plan.
#
# --reviewer aims the reply, the keys or the budget at the task's open
# review instead of its worker: the text or keys go to the reviewer agent
# (meta review_name), and --budget records review_budget. The watcher wakes
# the reviewer's `overbudget:` once per review budget, so a raised one
# re-arms it; raise it, then send the reviewer a reply to resume it. A
# reviewer has no status log, so nothing is appended and --resolve is
# refused.
#
# --reopen appends `reopened|<epoch>|reopen-<n>|<first line of the plan>` to
# the status log, which folds the task back to working, then copies the plan
# to ./fix-brief.md in the worktree (excluded from git like brief.md) and
# tells the worker to carry it out. The plan is the one the captain approved
# after a review; the worker's next done wakes, and is offered a review,
# like the first.
#
# For a `stack` task the worktree copy gains a "Committing this fix" section:
# one `git commit --fixup=<sha>` per finding, never rebase, autosquash or
# push, rerun the gate, then done. bin/sheepr-stack.sh squash folds the
# fixups in. --conflict leaves that section out: it marks a resolve-the-
# conflict plan written by bin/sheepr-stack.sh, which asks for a rebase.
#
# --approve-plan and --revise-plan answer the `plan` question of a task
# spawned with --plan, after the captain read its ./plan.md. Each resolves
# the `plan` key with fixed wording, because an approval worded loosely once
# left a worker still planning:
#
#   approve  "approved: build it now; the plan phase is over. Follow ./plan.md."
#            and records plan_approved=<epoch> in meta, which ends the
#            watcher's plan-violation check.
#   revise   "revise the plan: <text>. Edit nothing yet; rewrite ./plan.md
#            and ask the plan question again."
#
# --budget only records the new budget in meta; it sends nothing. The watcher
# wakes `overbudget:` once per budget, so a new budget re-arms it. To resume a
# worker the watcher stopped, raise the budget first, then send an ordinary
# reply. Resumed without a raise, it is still over and is stopped again.
#
# Refuses:
#   - to resolve a key that is not open. Closing a key nobody asked about
#     would hide the real question behind a fold that now looks clean.
#   - to retype a prompt into a composer that already holds one.
#   - to --reopen a task whose fold is not `done`: only finished work is
#     reopened, and a worker still running needs a reply, not a plan.
#   - to --reopen while a review is open: the findings come in first
#     (bin/sheepr-review.sh collect), then the plan is drafted from them.
#   - --reviewer when no review is open on the task, and --reviewer with
#     --resolve or --reopen: those belong to the worker's status log.
#   - to --reopen with a plan file that is missing, empty or still holds a
#     {{placeholder}}.
#   - --approve-plan or --revise-plan on a task not spawned with --plan, or
#     whose `plan` question is not open, and with --reviewer.
#
# The resolved line is written BEFORE the prompt is delivered. If the worker
# dies between the two, the record still shows the captain answered, and the
# reply can be redelivered. The reverse order could lose the answer entirely.

set -uo pipefail

# shellcheck source=bin/sheepr-herdr.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-herdr.sh"
# shellcheck source=bin/sheepr-status.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-status.sh"

[ $# -ge 2 ] || die "usage: sheepr-send.sh <task-id> <text> [--resolve <key>] | --keys <key>... | --budget <tokens> | --reopen <fix-brief> | --approve-plan | --revise-plan <text>"

ID=$1; shift
sheepr_validate_id "$ID"
sheepr_task_exists "$ID" || die "no such task: $ID"

ROLE=worker
if [ "$1" = "--reviewer" ]; then
  ROLE=reviewer; shift
  [ $# -ge 1 ] || die "usage: sheepr-send.sh <task-id> --reviewer <text> | --keys <key>... | --budget <tokens>"
  sheepr_review_open "$ID" || die "no review is open on $ID, so there is no reviewer to send to"
  case "$1" in --reopen|--resolve|--approve-plan|--revise-plan) die "$1 belongs to the worker, not the reviewer" ;; esac
  for a in "$@"; do [ "$a" != --resolve ] || die "--resolve belongs to the worker, not the reviewer: a reviewer has no status log"; done
fi

# --- budget mode: record a new budget ----------------------------------------

if [ "$1" = "--budget" ]; then
  [ $# -eq 2 ] || die "usage: sheepr-send.sh <task-id> --budget <tokens>"
  [[ $2 =~ ^[1-9][0-9]*$ ]] || die "--budget '$2' must be a positive integer (tokens)"
  BKEY=budget; WHO=''
  [ "$ROLE" = reviewer ] && { BKEY=review_budget; WHO='reviewer '; }
  old=$(sheepr_meta_get "$ID" "$BKEY") || old=''
  sheepr_meta_set "$ID" "$BKEY" "$2"
  printf '%sbudget for %s: %s -> %s\n' "$WHO" "$ID" "${old:-none}" "$2"
  exit 0
fi

# --- reopen mode: send a finished worker a fix plan --------------------------

if [ "$1" = "--reopen" ]; then
  CONFLICT=0
  if [ $# -eq 3 ] && [ "$3" = --conflict ]; then CONFLICT=1; set -- "$1" "$2"; fi
  [ $# -eq 2 ] || die "usage: sheepr-send.sh <task-id> --reopen <fix-brief> [--conflict]"
  PLAN=$2
  [ -f "$PLAN" ] || die "fix brief not found: $PLAN"
  [ -s "$PLAN" ] || die "fix brief is empty: $PLAN"
  if grep -q '{{[^}]*}}' "$PLAN"; then
    die "fix brief still contains placeholders: $(grep -o '{{[^}]*}}' "$PLAN" | sort -u | tr '\n' ' ')"
  fi
  fold=$(sheepr_status_fold "$ID")
  [ "${fold%%|*}" = done ] || die "refusing to reopen $ID: its fold is '${fold%%|*}', not done"
  sheepr_review_open "$ID" \
    && die "refusing to reopen $ID: a review is open; collect it first (sheepr-review.sh collect $ID)"
  WORKTREE=$(sheepr_meta_get "$ID" worktree) || die "task $ID has no recorded worktree"
  [ -d "$WORKTREE" ] || die "the worktree is gone: $WORKTREE"

  sheepr_herdr_require
  NAME=$(sheepr_meta_get "$ID" name) || NAME="sheepr-$ID"

  TASK_DIR=$(sheepr_task_dir "$ID")
  n=$(( $(grep -c '^reopened|' "$(sheepr_status_file "$ID")" 2>/dev/null || true) + 1 ))
  cp "$PLAN" "$TASK_DIR/fix-$n.md" || die "could not store the fix brief in $TASK_DIR"
  cp "$PLAN" "$WORKTREE/fix-brief.md" || die "could not write the fix brief into $WORKTREE"
  if [ "$CONFLICT" = 0 ] && [ "$(sheepr_meta_get "$ID" delivery 2>/dev/null)" = stack ]; then
    cat >>"$WORKTREE/fix-brief.md" <<'FIXUP'

---

## Committing this fix (stack delivery)

This branch sits in a stack of pull requests, so its history is rewritten
only by the supervisor.

- Make one `git commit --fixup=<sha>` per finding, where <sha> is the commit
  on this branch the finding is about.
- Never rebase, never autosquash, never push.
- Run the gate again, then write done with the final commit subject and
  `gate: ok`.
FIXUP
  fi
  EXCLUDE=$(git -C "$WORKTREE" rev-parse --git-path info/exclude 2>/dev/null)
  if [ -n "$EXCLUDE" ]; then
    case "$EXCLUDE" in /*) ;; *) EXCLUDE="$WORKTREE/$EXCLUDE" ;; esac
    mkdir -p "$(dirname "$EXCLUDE")"
    grep -qxF '/fix-brief.md' "$EXCLUDE" 2>/dev/null || printf '/fix-brief.md\n' >>"$EXCLUDE"
  fi

  # Recorded before delivery, for the same reason as a resolved line.
  sheepr_status_append "$ID" reopened "reopen-$n" "$(head -1 "$PLAN" | cut -c1-200)"
  printf 'reopened %s (reopen-%s)\n' "$ID" "$n"

  # The done that was woken for is over; the next one must wake.
  rm -f "$TASK_DIR/.woke" "$TASK_DIR/.done-woke"

  MSG='Your task is reopened. Read ./fix-brief.md and carry out that fix plan on this branch. Report in your status log exactly as before, and write done with the same delivery evidence when it is finished.'
  sheepr_agent_prompt_verified "$NAME" "$MSG" "$(sheepr_status_file "$ID")"
  case $? in
    0) printf 'delivered the fix plan to %s\n' "$ID" ;;
    3) die "worker $ID is parked at a dialog; the plan is recorded but not delivered: use --keys, then send it again" ;;
    4) die "the fix plan was submitted to $ID but it never started a turn" ;;
    *) die "could not deliver the fix plan to $ID; it is recorded in the status log" ;;
  esac
  exit 0
fi

# --- plan mode: end or redo a plan phase -------------------------------------
#
# Turned into an ordinary resolve of the `plan` key, so it is validated,
# recorded and delivered exactly like any other answer.

PLAN_MODE=''
case "$1" in
  --approve-plan)
    [ $# -eq 1 ] || die "usage: sheepr-send.sh <task-id> --approve-plan"
    PLAN_MODE=approve
    set -- 'approved: build it now; the plan phase is over. Follow ./plan.md.' --resolve plan
    ;;
  --revise-plan)
    [ $# -eq 2 ] && [ -n "$2" ] || die "usage: sheepr-send.sh <task-id> --revise-plan <text>"
    PLAN_MODE=revise
    set -- "revise the plan: $2. Edit nothing yet; rewrite ./plan.md and ask the plan question again." --resolve plan
    ;;
esac
if [ -n "$PLAN_MODE" ]; then
  [ "$(sheepr_meta_get "$ID" plan 2>/dev/null)" = 1 ] \
    || die "refusing to $PLAN_MODE a plan for $ID: it was not spawned with --plan"
  sheepr_status_open_keys "$ID" | grep -qxF plan \
    || die "refusing to $PLAN_MODE a plan for $ID: its plan question is not open"
fi

KEYS_MODE=0
if [ "${1:-}" = "--keys" ]; then
  KEYS_MODE=1; shift
  [ $# -ge 1 ] || die "--keys needs at least one key"
else
  TEXT=$1; shift
fi

RESOLVE=''
# A flag must carry its value. `shift 2` with one argument left shifts nothing
# and reports failure, so the loop would spin on the same argument forever.
while [ $# -gt 0 ] && [ "$KEYS_MODE" = 0 ]; do
  case "$1" in
    --resolve)
      [ $# -ge 2 ] || die "--resolve needs a value"
      RESOLVE=$2; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

# Validate the arguments before touching the environment, so a mistyped key is
# reported as a mistyped key rather than as a missing Herdr.
if [ -n "$RESOLVE" ] && ! sheepr_status_open_keys "$ID" | grep -qxF "$RESOLVE"; then
  open=$(sheepr_status_open_keys "$ID" | tr '\n' ' ')
  die "key '$RESOLVE' is not open on $ID (open: ${open:-none})"
fi

sheepr_herdr_require
if [ "$ROLE" = reviewer ]; then
  NAME=$(sheepr_meta_get "$ID" review_name) || NAME="rv-$ID"
  STATUS_FOR_PROMPT=''
  DEST="the reviewer of $ID"
else
  DEST=$ID
  NAME=$(sheepr_meta_get "$ID" name) || NAME="sheepr-$ID"
  STATUS_FOR_PROMPT=$(sheepr_status_file "$ID")
fi

# --- key mode: answer a dialog ---------------------------------------------

if [ "$KEYS_MODE" = 1 ]; then
  sheepr_agent_send_keys "$NAME" "$@" || die "could not send keys to $ID"
  printf 'sent keys to %s: %s\n' "$DEST" "$*"
  # The same reason as at the foot of this file, and it bites harder here: the
  # worker's next dialog carries the same wake signature as the one just
  # answered, so a stale .woke absorbs it and the supervisor is never told the
  # worker is parked again.
  rm -f "$(sheepr_task_dir "$ID")/.woke"
  exit 0
fi

# --- resolve ----------------------------------------------------------------

if [ -n "$RESOLVE" ]; then
  # The answer goes INTO the resolved line, not just into the terminal.
  # A worker that reads its own log must find the answer there: delivering it
  # only as a prompt leaves an empty resolved line that reads as "answered with
  # nothing", and the worker asks again.
  sheepr_status_append "$ID" resolved "$RESOLVE" "$TEXT"
  printf 'resolved %s on %s\n' "$RESOLVE" "$ID"
  if [ "$PLAN_MODE" = approve ]; then
    sheepr_meta_set "$ID" plan_approved "$(sheepr_now)"
    printf 'plan approved for %s\n' "$ID"
  fi
fi

# --- deliver ----------------------------------------------------------------

sheepr_agent_prompt_verified "$NAME" "$TEXT" "$STATUS_FOR_PROMPT"
case $? in
  0) printf 'delivered to %s\n' "$DEST" ;;
  3) die "worker $ID is parked at a dialog; use --keys to answer it" ;;
  4) die "the reply was submitted to $ID but it never started a turn" ;;
  *) die "could not deliver to $ID" ;;
esac

# Clear the wake suppression so the next thing this worker says is reported.
rm -f "$(sheepr_task_dir "$ID")/.woke"
