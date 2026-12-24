#!/bin/sh
# Re-runs the jobs of a workflow run that GitHub cancelled because no hosted runner ever picked
# them up ("The job was not acquired by Runner of type hosted even after multiple attempts").
# macOS arm64 runners have been short since 2026-11: such jobs are cancelled after 15 minutes
# in the queue, with no steps run, and the run reads as failed though nothing was tested.
#
#   scripts/rerun-unstarted.sh <run-id> [--dry-run]
#
# Leaves alone: real failures, runs cancelled by a person or by a newer push (their annotation
# says so), runs a newer run of the same workflow and branch has superseded, and runs already
# tried MAX_ATTEMPTS times. Waits DELAY seconds before re-running, to give capacity a chance.
set -eu

run="${1:?usage: rerun-unstarted.sh <run-id> [--dry-run]}"
dry_run="${2:-}"
repo="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
max_attempts="${MAX_ATTEMPTS:-5}"
delay="${DELAY:-0}"

say() { echo "run $run: $*"; }

latest_run() {
  gh api "repos/$repo/actions/workflows/$workflow/runs?branch=$branch&per_page=1" -q '.workflow_runs[0].id'
}

# Jobs that never got a runner. The annotation is what tells them apart: a job cancelled by a
# person or by `concurrency` also ends with no steps.
unstarted=0
for job in $(gh api "repos/$repo/actions/runs/$run/jobs?filter=latest&per_page=100" \
  -q '.jobs[] | select(.conclusion == "cancelled" and (.steps | length) == 0) | .id'); do
  if gh api "repos/$repo/check-runs/$job/annotations" -q '.[].message' |
    grep -q "not acquired by Runner"; then
    unstarted=$((unstarted + 1))
  fi
done
if [ "$unstarted" -eq 0 ]; then
  say "no job was left without a runner; nothing to do"
  exit 0
fi

attempt="$(gh api "repos/$repo/actions/runs/$run" -q .run_attempt)"
workflow="$(gh api "repos/$repo/actions/runs/$run" -q .workflow_id)"
branch="$(gh api "repos/$repo/actions/runs/$run" -q .head_branch)"
if [ "$attempt" -ge "$max_attempts" ]; then
  say "$unstarted job(s) got no runner, but this was attempt $attempt of $max_attempts; giving up"
  exit 0
fi
# Re-running a superseded run would test old code, and under CI's `concurrency` group it
# would cancel the newer run.
if [ "$(latest_run)" != "$run" ]; then
  say "$unstarted job(s) got no runner, but a newer run on $branch supersedes it; leaving it"
  exit 0
fi

if [ "$dry_run" = "--dry-run" ]; then
  say "would re-run $unstarted job(s) that got no runner (attempt $attempt of $max_attempts)"
  exit 0
fi
sleep "$delay"
if [ "$(latest_run)" != "$run" ]; then
  say "superseded while waiting; leaving it"
  exit 0
fi
say "re-running $unstarted job(s) that got no runner (attempt $attempt of $max_attempts)"
gh run rerun "$run" --failed -R "$repo"
