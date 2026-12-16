#!/usr/bin/env bash
# bin/sheepr-gh.sh - the gh adapter. THE ONLY file that runs `gh`.
#
# Owns: every call sheepr makes to GitHub through the gh CLI, so there is one
# seam to fake in tests and one place to read when gh changes. git is not
# here: every script runs git directly, and git is not the variable seam.
#
# Refuses: nothing itself. Every function returns gh's failure as its own,
# with stdout as gh printed it, and never dies: a die() inside a command
# substitution would only kill the subshell. Callers decide what a failure
# means. Call sheepr_gh_require first, in the caller's own shell.
#
# Sourced by the scripts that reach GitHub. One command of its own, for the
# supervisor after a `ci-failed: ... runner-starved` wake:
#
#   sheepr-gh.sh rerun-failed <task-id>
#
# reruns the failed jobs of the run that woke it (meta ci_run), on the
# task's pull request's repository. It refuses a task with no ci_run or no
# pull request. The rerun's jobs are new, so their result wakes again.

# shellcheck source=bin/sheepr-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sheepr-lib.sh"

sheepr_gh_require() {
  sheepr_require_tools gh jq
}

# --- pull requests --------------------------------------------------------------

# The head commit of a pull request, by URL or number.
sheepr_gh_pr_head() {  # <pr-url>
  gh pr view "$1" --json headRefOid -q .headRefOid 2>/dev/null
}

# A pull request's fields as JSON.
sheepr_gh_pr_view() {  # <number> <owner/repo> <fields>
  gh pr view "$1" -R "$2" --json "$3" 2>/dev/null
}

sheepr_gh_pr_diff() {  # <number> <owner/repo>
  gh pr diff "$1" -R "$2" 2>/dev/null
}

# --- the API --------------------------------------------------------------------

# The login gh is authenticated as.
sheepr_gh_user() {
  gh api user -q .login 2>/dev/null
}

# Every page of a list endpoint, filtered by <jq>; one array per page.
sheepr_gh_api_paginate() {  # <path> <jq>
  gh api "$1" --paginate --jq "$2" 2>/dev/null
}

# POST a review payload. Prints GitHub's answer, or gh's error output with
# it on failure, so the caller can read why.
sheepr_gh_post_review() {  # <owner/repo> <number> <payload-file>
  gh api "repos/$1/pulls/$2/reviews" -X POST --input "$3" 2>&1
}

# Run gh from <dir>. Print its stdout when it succeeds, its stderr when it
# fails, so a caller can show why without parsing warnings as output.
_sheepr_gh_in() {  # <dir> <gh-args...>
  local dir=$1 err out rc
  shift
  err=$(mktemp "${TMPDIR:-/tmp}/sheepr-gh-XXXXXX") || return 1
  out=$(cd "$dir" 2>/dev/null && gh "$@" 2>"$err"); rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$out"; else cat "$err"; fi
  rm -f "$err"
  return "$rc"
}

# --- issues ---------------------------------------------------------------------

# One issue, as JSON, read from the repository at <repo> (gh finds the
# GitHub repository from its remote). On failure prints gh's error instead.
sheepr_gh_issue() {  # <repo-path> <number>
  _sheepr_gh_in "$1" issue view "$2" --json number,title,body,comments,url
}

# --- a stack of pull requests -----------------------------------------------------

# Open a draft pull request of <head> into <base>. Prints its URL.
sheepr_gh_pr_create() {  # <dir> <base> <head> <title> <body-file>
  _sheepr_gh_in "$1" pr create --draft --base "$2" --head "$3" --title "$4" --body-file "$5"
}

# Link pull requests, given by number, bottom to top, into one stack on
# GitHub. Given numbers, gh stack link pushes nothing and needs no local
# stack catalog; a stack the PRs already belong to is updated, so re-linking
# the whole list is safe.
sheepr_gh_stack_link() {  # <dir> <remote> <base> <pr-number...>
  local dir=$1 remote=$2 base=$3
  shift 3
  _sheepr_gh_in "$dir" stack link --remote "$remote" --base "$base" "$@"
}

# Mark a draft pull request ready for review.
sheepr_gh_pr_ready() {  # <pr-url>
  _sheepr_gh_in . pr ready "$1"
}

# --- CI ---------------------------------------------------------------------------

# The CI verdict for a pull request's current head, as one tab-separated line:
#
#   pending <sha>            a check is still queued or running
#   passed  <sha>            every check succeeded, or was skipped or neutral
#   none    <sha>            the head has no checks at all
#   failed  <sha> <check> <url> <run-id>
#   starved <sha> <check> <url> <run-id>
#
# A failure is reported as soon as one check fails, before the rest finish.
# It is `starved` when GitHub could not give it a runner: a STARTUP_FAILURE,
# or a CANCELLED job that ran no step at all. <run-id> is empty for a commit
# status that is not a GitHub Actions run. Return 1 when gh cannot read it.
sheepr_gh_ci() {  # <pr-url>
  local json first sha name url conclusion run job steps verdict
  json=$(gh pr view "$1" --json headRefOid,statusCheckRollup 2>/dev/null) || return 1
  sha=$(printf '%s' "$json" | jq -r '.headRefOid // empty') || return 1
  [ -n "$sha" ] || return 1
  first=$(printf '%s' "$json" | jq -r '
    [.statusCheckRollup // [] | .[]
     | if .__typename == "StatusContext" or (has("context") and (has("status") | not)) then
         {name: .context, url: (.targetUrl // ""), done: (.state != "PENDING" and .state != "EXPECTED"),
          bad: (.state == "FAILURE" or .state == "ERROR"), conclusion: .state}
       else
         {name: (.name // .workflowName // "check"), url: (.detailsUrl // ""), done: (.status == "COMPLETED"),
          bad: ((.conclusion // "") | IN("FAILURE", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED")),
          conclusion: (.conclusion // "")}
       end] as $c
    | if ($c | length) == 0 then "none"
      elif any($c[]; .bad) then ($c | map(select(.bad)) | .[0] | "bad\t\(.name)\t\(.url)\t\(.conclusion)")
      elif any($c[]; .done | not) then "pending"
      else "passed" end') || return 1
  case "$first" in
    none|pending|passed) printf '%s\t%s\n' "$first" "$sha"; return 0 ;;
  esac
  IFS=$'\t' read -r _ name url conclusion <<<"$first"
  run=''; job=''
  [[ $url =~ /actions/runs/([0-9]+) ]] && run=${BASH_REMATCH[1]}
  [[ $url =~ /job/([0-9]+) ]] && job=${BASH_REMATCH[1]}
  verdict=failed
  if [ "$conclusion" = STARTUP_FAILURE ]; then
    verdict=starved
  elif [ "$conclusion" = CANCELLED ] && [ -n "$job" ] \
       && [[ $1 =~ ^https://github\.com/([^/]+/[^/]+)/pull/ ]]; then
    steps=$(gh api "repos/${BASH_REMATCH[1]}/actions/jobs/$job" --jq '.steps | length' 2>/dev/null) || steps=''
    [ "$steps" = 0 ] && verdict=starved
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "$sha" "$name" "$url" "$run"
}

# Rerun the failed jobs of one Actions run.
sheepr_gh_rerun_failed() {  # <owner/repo> <run-id>
  _sheepr_gh_in . run rerun "$2" --failed -R "$1"
}

# --- cli --------------------------------------------------------------------------

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  set -uo pipefail
  case "${1:-}" in
    rerun-failed)
      [ $# = 2 ] || die "usage: sheepr-gh.sh rerun-failed <task-id>"
      sheepr_validate_id "$2"
      sheepr_task_exists "$2" || die "no such task: $2"
      run=$(sheepr_meta_get "$2" ci_run) || run=''
      [ -n "$run" ] || die "refusing to rerun for $2: no failed Actions run is recorded (meta ci_run)"
      url=$(sheepr_meta_get "$2" pr) || url=''
      [[ $url =~ ^https://github\.com/([^/]+/[^/]+)/pull/[0-9]+$ ]] \
        || die "refusing to rerun for $2: '$url' is not a GitHub pull request URL"
      sheepr_gh_require
      out=$(sheepr_gh_rerun_failed "${BASH_REMATCH[1]}" "$run") \
        || die "gh could not rerun run $run: $(printf '%s' "$out" | head -1)"
      printf 'reran the failed jobs of run %s for %s\n' "$run" "$2"
      ;;
    *) die "usage: sheepr-gh.sh rerun-failed <task-id>" ;;
  esac
fi
