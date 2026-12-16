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

finish
