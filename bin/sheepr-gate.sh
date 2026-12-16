#!/usr/bin/env bash
# bin/sheepr-gate.sh - the check a task's work must pass before it is done.
#
# Usage:
#   sheepr-gate.sh --repo <path>     print the gate for a repository
#   sheepr-gate.sh <task-id>         print the gate for a task's repository
#   sheepr-gate.sh <task-id> run     run it in the task's worktree
#
# Prints `<name>\t<command>`. Exit 0 when a rule matched, 3 when none did
# (`no gate configured for <repo>`), 1 on a refusal.
#
# run executes the command with `bash -c` from the root of the task's
# worktree, its full output in tasks/<id>/gate.log, and prints one of:
#
#   GATE-OK <name>
#   GATE-FAILED <name> exit <rc>         then the last SHEEPR_GATE_TAIL lines
#   GATE-FAILED <name> timed out after <n>s
#
# A pass records `gate_ok=<HEAD sha>` in meta, a failure clears it. Exit 0
# passed, 1 failed or refused, 3 no gate configured.
#
# Owns: reading the `gates` table (its format is documented in the header of
# `gates` itself), choosing the first matching rule, and running it.
#
# Refuses:
#   - a malformed gates file: a line with fewer than three columns, a bad
#     rule name, or an empty glob or command. A broken table is reported,
#     not half-read.
#   - to run for a task whose worktree is gone.
#
# It does not require a clean worktree: the worker runs the gate before it
# commits, and the supervisor runs it again on what was committed.
#
# Environment:
#   SHEEPR_GATES         the gates file. Default: gates at the sheepr root.
#   SHEEPR_GATE_TIMEOUT  seconds a run may take (1800).
#   SHEEPR_GATE_TAIL     lines of output printed on a failure (20).

set -uo pipefail

# shellcheck source=bin/sheepr-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-lib.sh"

SHEEPR_GATES=${SHEEPR_GATES:-$SHEEPR_ROOT/gates}
SHEEPR_GATE_TIMEOUT=${SHEEPR_GATE_TIMEOUT:-1800}
SHEEPR_GATE_TAIL=${SHEEPR_GATE_TAIL:-20}

usage() {
  sed -n '3,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

trim() {  # <text>
  local t=$1
  t=${t#"${t%%[![:space:]]*}"}
  t=${t%"${t##*[![:space:]]}"}
  printf '%s' "$t"
}

# Print "<name>\t<command>" for the first rule matching <repo>. Return 3 when
# none does. Die on a malformed file, before matching anything.
gate_for() {  # <repo-abs-path>
  local repo=$1 line n=0 name glob cmd rest
  local -a names=() globs=() cmds=()
  [ -f "$SHEEPR_GATES" ] || return 3
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [[ $line =~ ^[[:space:]]*$ ]] && continue
    [[ $line =~ ^[[:space:]]*# ]] && continue
    case "$line" in *'|'*'|'*) ;; *) die "$SHEEPR_GATES line $n: needs three columns: name | repo-glob | command" ;; esac
    name=$(trim "${line%%|*}")
    rest=${line#*|}
    glob=$(trim "${rest%%|*}")
    cmd=$(trim "${rest#*|}")
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "$SHEEPR_GATES line $n: '$name' is not a rule name"
    [ -n "$glob" ] || die "$SHEEPR_GATES line $n: the repo-glob is empty"
    [ -n "$cmd" ] || die "$SHEEPR_GATES line $n: the command is empty"
    names+=("$name"); globs+=("$glob"); cmds+=("$cmd")
  done <"$SHEEPR_GATES"

  local i
  for i in "${!names[@]}"; do
    # shellcheck disable=SC2053  # the glob is meant to match as a pattern
    if [[ $repo == ${globs[$i]} ]]; then
      printf '%s\t%s\n' "${names[$i]}" "${cmds[$i]}"
      return 0
    fi
  done
  return 3
}

[ $# -ge 1 ] || usage

if [ "$1" = --repo ]; then
  [ $# -eq 2 ] || usage
  REPO=$(cd "$2" 2>/dev/null && pwd) || die "repo path not found: $2"
  gate_for "$REPO" && exit 0
  printf 'no gate configured for %s\n' "$REPO"
  exit 3
fi

case "$1" in -h|--help) usage ;; esac
ID=$1; shift
sheepr_validate_id "$ID"
sheepr_task_exists "$ID" || die "no such task: $ID"
REPO=$(sheepr_meta_get "$ID" repo) || die "task $ID has no recorded repo"

case "${1:-}" in
  '')
    gate_for "$REPO" && exit 0
    printf 'no gate configured for %s\n' "$REPO"
    exit 3
    ;;
  run) [ $# -eq 1 ] || usage ;;
  *) usage ;;
esac

WORKTREE=$(sheepr_meta_get "$ID" worktree) || die "task $ID has no recorded worktree"
[ -d "$WORKTREE" ] || die "refusing to run the gate for $ID: the worktree is gone: $WORKTREE"

GATE=$(gate_for "$REPO"); rc=$?
if [ "$rc" = 3 ]; then
  printf 'no gate configured for %s\n' "$REPO"
  exit 3
fi
[ "$rc" = 0 ] || exit 1
NAME=${GATE%%$'\t'*}
CMD=${GATE#*$'\t'}

LOG="$(sheepr_task_dir "$ID")/gate.log"
( cd "$WORKTREE" && sheepr_run_bounded "$SHEEPR_GATE_TIMEOUT" "$LOG" bash -c "$CMD" )
rc=$?

if [ "$rc" = 0 ]; then
  sheepr_meta_set "$ID" gate_ok "$(git -C "$WORKTREE" rev-parse HEAD 2>/dev/null)"
  printf 'GATE-OK %s\n' "$NAME"
  exit 0
fi

sheepr_meta_set "$ID" gate_ok ''
if [ "$rc" = 124 ]; then
  printf 'GATE-FAILED %s timed out after %ss\n' "$NAME" "$SHEEPR_GATE_TIMEOUT"
else
  printf 'GATE-FAILED %s exit %s\n' "$NAME" "$rc"
fi
tail -n "$SHEEPR_GATE_TAIL" "$LOG" 2>/dev/null
exit 1
