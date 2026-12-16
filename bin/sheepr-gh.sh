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
