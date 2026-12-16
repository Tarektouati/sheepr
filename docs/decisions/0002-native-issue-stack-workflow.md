# 0002 - The issue, plan, stack, review and CI loop, made native

Status: accepted, built.
Date: 2026-12-16.
Built: 2026-12-16.

## Why

For several rounds the captain ran one loop by hand in Herdr:

1. one agent per GitHub issue, each in its own worktree;
2. it plans first, and its design questions and plan reach the captain;
3. it builds and passes a local gate;
4. each finished branch becomes a draft pull request in a stack, in finish
   order;
5. a read-only semantic review runs per pull request and posts nothing;
6. approved findings come back as fixup commits, which are autosquashed and
   restacked, and nothing is pushed without the captain's word;
7. CI is watched, and a failure goes back to the owning agent;
8. pull requests are made ready when asked, the captain merges, and the
   worktrees are cleaned up and main is pulled.

sheepr already had spawn, route, the watcher, questions, the reviewer,
`--reopen` and a teardown that proves the work landed. It had no plan phase,
no issue intake, no gate, no stacked delivery, no CI wakes and no land step.
The goal is that the captain says "do #181 #177 #184" and sheepr runs the
whole loop.

## What we decided

| topic | decision | why |
|---|---|---|
| Plan phase | Through the protocol, for every harness: `sheepr-spawn.sh --plan` tells the worker to read, ask, write `./plan.md`, ask the `plan` question and stop | Plan modes differ per harness; the status log is the one channel every worker has |
| Plan approval | `sheepr-send.sh --approve-plan` / `--revise-plan`, with fixed explicit wording | Approval by hand once left a worker still planning: "approved" alone was not read as "build now" |
| Plan discipline | The watcher wakes `blocked: plan-violation` on a commit or change since `spawn_head` before approval | A protocol plan phase depends on the worker; the watcher checks it at no token cost |
| Issue intake | `sheepr-spawn.sh --issue <n>[,<n>]` appends the issues to the brief as quoted, untrusted data; the task id stays required | The issue is the request, but its text is someone else's, not instructions |
| Gate | A `gates` file (`name \| repo-glob \| command`, first match wins), run by `bin/sheepr-gate.sh`; the worker runs it before done, the supervisor runs it again | One policy per repository, like `routes`; the supervisor does not take a worker's word |
| No gate | Not a refusal: the brief says so and the done says `gate: none` | A repository without one is common; the captain is told, not blocked |
| Gate syntax | The command is the rest of the line after the second `\|`; only whole-line `#` is a comment | Real gates use pipes and `#` |
| Stack delivery | A new delivery mode `stack`: the worker commits and never pushes; `bin/sheepr-stack.sh` does the rest | The order and the pushes are fleet-wide decisions no single worker can make |
| Stacks per repository | One | Matches "do these issues"; keeps add, squash and land simple |
| First push | `stack add` rebases and runs the gate, then only prints the push and the draft PR; `--yes` does them | Nothing reaches the remote without the captain's word |
| Linking | `gh stack link --remote R --base B <every PR number>`, re-run whole each time | `link` needs no local stack catalog, so worktrees and several local stacks do not confuse it; with PR numbers it never pushes; re-linking is idempotent, so no stack number is kept |
| Fixes in a stack | One `git commit --fixup` per finding; `stack squash` autosquashes, checks the tree is unchanged, reruns the gate and restacks later tasks; `stack push` is an atomic force-with-lease against the recorded `pushed_head`, printed without `--yes` | A worker rewriting history under a stack breaks every task above it |
| Conflicts | `stack` aborts the rebase and reopens the owning worker with a resolve-conflicts brief | The supervisor never edits project code, and a conflict is code |
| gh | `bin/sheepr-gh.sh` is the only file that runs `gh`; the review's calls move into it; git stays direct | One seam to fake, like the herdr and flock adapters |
| CI | The watcher polls the PR of every `stack` or `pr` task once its done has woken, at most once per `SHEEPR_CI_POLL`, and wakes `ci-passed:` or `ci-failed:` once per head sha and failing job | Zero token cost while waiting; a new push or a rerun re-arms by itself, so no `ci_head` is kept |
| Runner starvation | A failed check with no runner (startup failure, or cancelled with no steps) wakes `ci-failed: … runner-starved` | The fix is a rerun (`sheepr-gh.sh rerun-failed`), not a reopen |
| Land | `stack land` tears down each merged task bottom up, then pulls the base with `--ff-only` only when the checkout is on it and clean | Teardown keeps its proof; a dirty or moved checkout is the captain's |

## What we rejected

- **Harness plan modes.** Each harness has its own, some have none, and an
  approval there does not reach the status log.
- **`gh stack init` and local stack tracking.** It shares one catalog across
  worktrees and refused when the base belonged to several stacks.
- **A `ci_head` key.** The PR's head sha is already the right signature.
- **Workers pushing in a stack.** One force-push in the wrong order breaks
  every branch above it.
- **Routing git through an adapter.** Every script already runs git directly,
  and git is not the variable seam gh is.

## Consequences

- New files: `gates`, `bin/sheepr-gate.sh`, `bin/sheepr-stack.sh`,
  `bin/sheepr-gh.sh`, and stack state in `tasks/.stacks/`.
- New meta: `plan`, `plan_approved`, `spawn_head`, `issues`, `issue_title`,
  `gate`, `gate_ok`, `stack_onto`, `pushed_head`, `pr`, `pr_number`,
  `stack_pos`, `ci_run`.
- New wakes: `ci-passed:`, `ci-failed:`, and `blocked: … plan-violation`.
- The watcher now runs git (for unapproved plans only) and gh (throttled).
- The real `gh stack link` and `statusCheckRollup` behaviour is proven only
  by a live run; the tests use a fake gh.
- New vocabulary in `CONTEXT.md`: plan phase, gate, stack, fixup, land, CI
  wake.
