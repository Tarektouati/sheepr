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
# Sourced by the scripts that reach GitHub. Not executable on its own.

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

# --- issues ---------------------------------------------------------------------

# One issue, as JSON, read from the repository at <repo> (gh finds the
# GitHub repository from its remote). On failure prints gh's error instead.
sheepr_gh_issue() {  # <repo-path> <number>
  local err out rc
  err=$(mktemp "${TMPDIR:-/tmp}/sheepr-gh-XXXXXX") || return 1
  out=$(cd "$1" 2>/dev/null && gh issue view "$2" --json number,title,body,comments,url 2>"$err"); rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$out"; else cat "$err"; fi
  rm -f "$err"
  return "$rc"
}
