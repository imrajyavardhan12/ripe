#!/bin/sh
# Re-runs a workflow run whose only problem is that GitHub never gave some of its jobs a runner
# ("The job was not acquired by Runner of type hosted even after multiple attempts"). macOS arm64
# runners have been short since 2026-11: such jobs are cancelled after 15 minutes in the queue
# with no steps run, and the run reads as failed though nothing was tested.
#
#   scripts/rerun-unstarted.sh <run-id> [--dry-run]
#
# Re-runs only when every job of the latest attempt passed, was skipped, or never got a runner,
# so a real failure or a person's cancel is never retried away. Also leaves alone runs that a
# newer run of the same workflow and branch supersedes. After each re-run it waits for the run
# to finish and decides again, up to MAX_ATTEMPTS attempts in all (GitHub sends no event for a
# re-run made with the workflow's own token, so this job does the retrying itself).
# Tested by scripts/rerun-unstarted.test.sh.
set -eu

run="${1:?usage: rerun-unstarted.sh <run-id> [--dry-run]}"
mode="${2:-}"
repo="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
max_attempts="${MAX_ATTEMPTS:-5}"
delay="${DELAY:-0}"  # before each decision, to give capacity a chance
poll="${POLL:-60}"
max_polls="${MAX_POLLS:-300}"  # 5 hours at one a minute
tab="$(printf '\t')"

# printf, not echo: echo would turn an escaped `\n` in a job name back into a new line, which
# GitHub could read as a workflow command.
say() { printf 'run %s: %s\n' "$run" "$*"; }

# Sets `unstarted` (jobs that never got a runner) and `blocker` (why not to re-run, or empty).
# Not called from a condition, so `set -e` still stops the script when an API call fails.
decide() {
  unstarted=0
  blocker=""
  jobs="$(gh api "repos/$repo/actions/runs/$run/jobs?filter=latest&per_page=100" \
    -q '.jobs[] | [.id, (.conclusion // "unfinished"), (.steps | length), .name] | @tsv')"
  while IFS="$tab" read -r id conclusion steps name; do
    [ -n "$id" ] || continue
    case "$conclusion" in success | skipped) continue ;; esac
    if [ "$conclusion" = cancelled ] && [ "$steps" = 0 ]; then
      # A person's cancel or `concurrency` also leaves no steps; the annotation tells them apart.
      annotations="$(gh api "repos/$repo/check-runs/$id/annotations" -q '.[].message')"
      case "$annotations" in
        *"not acquired by Runner"*)
          unstarted=$((unstarted + 1))
          continue
          ;;
      esac
    fi
    blocker="job \"$name\" ended $conclusion, not for want of a runner"
    return 0
  done <<EOF
$jobs
EOF
  [ "$unstarted" -gt 0 ] || blocker="no job was left without a runner"
}

# Sets `latest`: the newest run of this workflow for the same branch of the same repository, started
# the same way (push or pull request). A fork's `main`, or a pull request beside a push, only shares
# the branch name: CI's concurrency group keeps those apart, so they don't supersede this run. If
# none of the newest 50 match, `latest` is "null" and the run is left alone. A statement, not a
# condition, so a failed API call stops the script instead of reading as "superseded".
find_latest() {
  workflow="$(gh api "repos/$repo/actions/runs/$run" -q .workflow_id)"
  branch="$(gh api "repos/$repo/actions/runs/$run" -q .head_branch)"
  event="$(gh api "repos/$repo/actions/runs/$run" -q .event)"
  head_repo="$(gh api "repos/$repo/actions/runs/$run" -q .head_repository.full_name)"
  latest="$(gh api -X GET "repos/$repo/actions/workflows/$workflow/runs" -f branch="$branch" -f event="$event" \
    -f per_page=50 -q "[.workflow_runs[] | select(.head_repository.full_name == \"$head_repo\")][0].id")"
}

[ "$mode" != "--dry-run" ] || delay=0
while :; do
  # Wait first, then decide on what the run looks like now: a decision made before the wait
  # could re-run an attempt someone started meanwhile.
  sleep "$delay"
  decide
  if [ -n "$blocker" ]; then
    say "$blocker; nothing to do"
    exit 0
  fi
  attempt="$(gh api "repos/$repo/actions/runs/$run" -q .run_attempt)"
  if [ "$attempt" -ge "$max_attempts" ]; then
    say "$unstarted job(s) got no runner, but this was attempt $attempt of $max_attempts; giving up"
    exit 0
  fi
  # Re-running a superseded run would test old code, and under CI's `concurrency` group it
  # would cancel the newer run.
  find_latest
  if [ "$latest" != "$run" ]; then
    say "$unstarted job(s) got no runner, but a newer run supersedes it; leaving it"
    exit 0
  fi
  if [ "$mode" = "--dry-run" ]; then
    say "would re-run $unstarted job(s) that got no runner (attempt $attempt of $max_attempts)"
    exit 0
  fi
  say "re-running $unstarted job(s) that got no runner (attempt $attempt of $max_attempts)"
  gh run rerun "$run" --failed -R "$repo"
  # Wait for a newer attempt (ours, or one someone else started) to finish. The old attempt
  # still reads as completed until GitHub queues the new one.
  polls=0
  while :; do
    state="$(gh api "repos/$repo/actions/runs/$run" -q '"\(.run_attempt) \(.status)"')"
    [ "${state% *}" -gt "$attempt" ] && [ "${state#* }" = completed ] && break
    polls=$((polls + 1))
    if [ "$polls" -ge "$max_polls" ]; then
      say "the re-run hasn't finished after $polls checks; stopping"
      exit 1
    fi
    sleep "$poll"
  done
done
