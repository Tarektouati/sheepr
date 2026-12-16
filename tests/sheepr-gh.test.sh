#!/usr/bin/env bash
# tests/sheepr-gh.test.sh - the gh adapter, and that nothing bypasses it.
#
# bin/sheepr-gh.sh is the only file that runs gh. The guard below fails the
# suite if another script gains a gh command, so the seam the other tests
# fake stays the only way out to GitHub.

. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
. "$SHEEPR_ROOT/bin/sheepr-gh.sh"

begin

use_fake_gh

# --- nothing else runs gh ------------------------------------------------------

offenders=''
for f in "$SHEEPR_ROOT"/bin/*.sh; do
  [ "$(basename "$f")" = sheepr-gh.sh ] && continue
  hits=$(grep -nE '(^|[;&|(])[[:space:]]*gh[[:space:]]' "$f" | grep -vE '^[0-9]+:[[:space:]]*#') || true
  [ -z "$hits" ] || offenders="$offenders $(basename "$f"):${hits%%:*}"
done
is "$offenders" '' 'no script but bin/sheepr-gh.sh runs gh'

# --- the calls --------------------------------------------------------------------

gh_answer pr-view 'abc123'
is "$(sheepr_gh_pr_head https://github.com/o/r/pull/5)" 'abc123' 'pr_head prints the head gh reports'
is "$(tail -1 "$FAKE_GH_DIR/calls")" 'pr view https://github.com/o/r/pull/5 --json headRefOid -q .headRefOid' \
  'and asks gh for exactly the head'

gh_answer pr-view '' 1
sheepr_gh_pr_head https://github.com/o/r/pull/5 >/dev/null; rc=$?
is "$rc" '1' 'a gh failure is returned, not swallowed'

gh_answer api-repos_o_r_pulls_5_reviews '{"html_url":"u"}'
out=$(sheepr_gh_post_review o/r 5 /tmp/payload)
is "$out" '{"html_url":"u"}' 'post_review prints what GitHub answered'
is "$(tail -1 "$FAKE_GH_DIR/calls")" 'api repos/o/r/pulls/5/reviews -X POST --input /tmp/payload' \
  'and posts the payload file'

# --- the CI verdict ------------------------------------------------------------------

ci() {  # <rollup-json>
  gh_reset
  gh_answer pr-view "{\"headRefOid\":\"abc123\",\"statusCheckRollup\":$1}"
  sheepr_gh_ci https://github.com/o/r/pull/5
}
run_ok='{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/1/job/2"}'
run_skip='{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":""}'
run_busy='{"__typename":"CheckRun","name":"slow","status":"IN_PROGRESS","conclusion":null,"detailsUrl":""}'
run_bad='{"__typename":"CheckRun","name":"go test","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/77/job/88"}'
run_start='{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"STARTUP_FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/7/job/8"}'
run_cancel='{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/7/job/9"}'
status_pending='{"__typename":"StatusContext","context":"ci/legacy","state":"PENDING","targetUrl":"u"}'
status_bad='{"__typename":"StatusContext","context":"ci/legacy","state":"ERROR","targetUrl":"https://ci.example/1"}'

is "$(ci '[]')" $'none\tabc123' 'a head with no checks is none'
is "$(ci "[$run_ok,$run_skip]")" $'passed\tabc123' 'success and skipped pass'
is "$(ci "[$run_ok,$run_busy]")" $'pending\tabc123' 'a running check is pending'
is "$(ci "[$run_ok,$status_pending]")" $'pending\tabc123' 'a pending commit status is pending'
is "$(ci "[$run_busy,$run_bad]")" $'failed\tabc123\tgo test\thttps://github.com/o/r/actions/runs/77/job/88\t77' \
  'one failure is reported at once, with its check, link and run'
is "$(ci "[$status_bad]")" $'failed\tabc123\tci/legacy\thttps://ci.example/1\t' 'a failed commit status has no run'
is "$(ci "[$run_start]")" $'starved\tabc123\tbuild\thttps://github.com/o/r/actions/runs/7/job/8\t7' \
  'a startup failure is runner starvation'

out=$(gh_reset; gh_answer pr-view "{\"headRefOid\":\"abc123\",\"statusCheckRollup\":[$run_cancel]}"
      gh_answer api-repos_o_r_actions_jobs_9 '0'; sheepr_gh_ci https://github.com/o/r/pull/5)
is "$out" $'starved\tabc123\tbuild\thttps://github.com/o/r/actions/runs/7/job/9\t7' 'a cancelled job that ran no step is runner starvation'
out=$(gh_reset; gh_answer pr-view "{\"headRefOid\":\"abc123\",\"statusCheckRollup\":[$run_cancel]}"
      gh_answer api-repos_o_r_actions_jobs_9 '4'; sheepr_gh_ci https://github.com/o/r/pull/5)
is "${out%%$'\t'*}" 'failed' 'a cancelled job that ran steps is a failure'

gh_reset; gh_answer pr-view '' 1
sheepr_gh_ci https://github.com/o/r/pull/5 >/dev/null; rc=$?
is "$rc" '1' 'an unreadable PR returns 1, not a verdict'

# --- rerun-failed ------------------------------------------------------------------

mkdir -p "$SHEEPR_HOME/tasks/rr"
printf 'pr=https://github.com/o/r/pull/5\n' >"$SHEEPR_HOME/tasks/rr/meta"
out=$("$SHEEPR_ROOT/bin/sheepr-gh.sh" rerun-failed rr 2>&1); rc=$?
is "$rc" '1' 'rerun-failed with no recorded run is refused'
printf 'ci_run=77\n' >>"$SHEEPR_HOME/tasks/rr/meta"
gh_reset
out=$("$SHEEPR_ROOT/bin/sheepr-gh.sh" rerun-failed rr 2>&1); rc=$?
is "$rc" '0' 'rerun-failed reruns the recorded run'
is "$(cat "$FAKE_GH_DIR/calls")" 'run rerun 77 --failed -R o/r' 'only its failed jobs, on the PR'"'"'s repository'

finish
