#!/bin/sh
# Tests scripts/rerun-unstarted.sh against a stub `gh` answering from fixtures. Needs jq. Each case
# gets 20 seconds (perl's alarm; macOS has no `timeout`), so a waiting loop that never ends fails.
#
#   sh scripts/rerun-unstarted.test.sh
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
failures=0

# The stub: `gh api [-X GET] <path> [-f k=v]… -q <filter>` reads $FIX/<file>; `gh run rerun`
# is logged and bumps the run to its next attempt with the jobs from after.json.
cat > "$work/bin/gh" <<'STUB'
#!/bin/sh
if [ "$1 $2" = "run rerun" ]; then
  echo rerun >> "$FIX/reruns"
  [ -f "$FIX/after.json" ] && cp "$FIX/after.json" "$FIX/jobs.json"
  jq ".run_attempt += ${BUMP:-1}" "$FIX/run.json" > "$FIX/run.next" && mv "$FIX/run.next" "$FIX/run.json"
  exit 0
fi
path=""; filter="."; event=""
while [ $# -gt 0 ]; do
  case "$1" in
    repos/*) path="$1" ;;
    -q) filter="$2"; shift ;;
    -f) case "$2" in event=*) event="${2#event=}" ;; esac; shift ;;
  esac
  shift
done
# Like GitHub, `event=` narrows the workflow's runs.
[ -z "$event" ] || filter=".workflow_runs |= map(select(.event == \"$event\")) | $filter"
case "$path" in
  */runs/*/jobs*) file=jobs.json ;;
  */check-runs/*/annotations) file="annotations-$(echo "$path" | sed 's#.*/check-runs/\([0-9]*\)/.*#\1#').json" ;;
  */workflows/*/runs) file=latest.json ;;
  */actions/runs/*) file=run.json ;;
esac
[ -f "$FIX/$file" ] || { echo "stub: no $file" >&2; exit 1; }
jq -r "$filter" "$FIX/$file"
STUB
chmod +x "$work/bin/gh"

# The stub `sleep`: on its first call, the run changes to $FIX/during.json, as if someone re-ran
# it during the wait. Otherwise it returns at once.
cat > "$work/bin/sleep" <<'STUB'
#!/bin/sh
if [ -f "$FIX/during.json" ]; then mv "$FIX/during.json" "$FIX/jobs.json"; fi
STUB
chmod +x "$work/bin/sleep"

unstarted='[{"message": "The job was not acquired by Runner of type hosted even after multiple attempts"}, {"message": "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."}]'
concurrency='[{"message": "Canceling since a higher priority waiting request for ci-refs/heads/main exists"}]'

job() { echo "{\"id\": $1, \"name\": \"$2\", \"conclusion\": \"$3\", \"steps\": $(if [ "$4" = 0 ]; then echo '[]'; else echo '[{}]'; fi)}"; }

# case_ <name> <expected output> <expected re-runs, or `fails`> <jobs…>
# Settings: MODE, ATTEMPT, LATEST (newest run id), NEWER (a newer run's JSON, listed first), AFTER (jobs once re-run), DURING (jobs once the
# first wait ends), BUMP (attempts a
# re-run adds; 0 = GitHub never starts it), NO_ANNOTATIONS, NO_LATEST (that API call fails).
case_() {
  name="$1" expected="$2" reruns="$3"
  shift 3
  fix="$work/$name"
  mkdir -p "$fix"
  echo "{\"jobs\": [$(IFS=,; echo "$*")]}" > "$fix/jobs.json"
  this='"event": "push", "head_repository": {"full_name": "o/r"}'
  echo "{\"run_attempt\": ${ATTEMPT:-1}, \"status\": \"completed\", \"workflow_id\": 42, \"head_branch\": \"main\", $this}" > "$fix/run.json"
  [ -n "${NO_LATEST:-}" ] ||
    echo "{\"workflow_runs\": [${NEWER:+$NEWER, }{\"id\": ${LATEST:-100}, $this}]}" > "$fix/latest.json"
  [ -n "${NO_ANNOTATIONS:-}" ] || echo "$unstarted" > "$fix/annotations-1.json"
  echo "$concurrency" > "$fix/annotations-2.json"
  echo '[]' > "$fix/annotations-3.json"
  [ -z "${AFTER:-}" ] || echo "{\"jobs\": [$AFTER]}" > "$fix/after.json"
  [ -z "${DURING:-}" ] || echo "{\"jobs\": [$DURING]}" > "$fix/during.json"
  status=0
  output="$(FIX="$fix" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r DELAY=0 POLL=0 \
    MAX_POLLS=5 perl -e 'alarm shift; exec @ARGV' 20 sh "$here/rerun-unstarted.sh" 100 ${MODE:+"$MODE"} 2>&1)" || status=$?
  count=0
  [ ! -f "$fix/reruns" ] || count="$(wc -l < "$fix/reruns" | tr -d ' ')"
  # `VAR=x case_ …` keeps VAR set afterwards in POSIX shells: clear the settings for the next case.
  unset MODE ATTEMPT LATEST NEWER AFTER DURING NO_ANNOTATIONS NO_LATEST BUMP
  if [ "$reruns" = fails ]; then
    [ "$status" -ne 0 ] && return 0
    echo "FAIL $name: expected a non-zero exit, got: $output"
    failures=$((failures + 1))
    return 0
  fi
  case "$output" in
    *"$expected"*) [ "$count" = "$reruns" ] && return 0 ;;
  esac
  echo "FAIL $name: expected \"$expected\" and $reruns re-run(s), got $count: $output"
  failures=$((failures + 1))
}

ok_build="$(job 1 build cancelled 0)"
MODE=--dry-run case_ only-unstarted "would re-run 1 job(s)" 0 "$ok_build" "$(job 9 'accuracy (macos-26)' skipped 0)"
MODE=--dry-run case_ real-failure-beside-unstarted 'job "accuracy (macos-26)" ended failure' 0 \
  "$(job 1 'accuracy (macos-15)' cancelled 0)" "$(job 4 'accuracy (macos-26)' failure 7)"
MODE=--dry-run case_ person-cancel-beside-unstarted 'job "accuracy (macos-26)" ended cancelled' 0 \
  "$(job 1 'accuracy (macos-15)' cancelled 0)" "$(job 3 'accuracy (macos-26)' cancelled 0)"
MODE=--dry-run case_ concurrency-cancel 'job "test" ended cancelled' 0 "$(job 2 test cancelled 0)"
MODE=--dry-run case_ all-passed "no job was left without a runner" 0 "$(job 5 test success 11)"
MODE=--dry-run LATEST=101 case_ superseded "a newer run supersedes it" 0 "$ok_build"
# Runs that only share the branch name (a fork's `main`, a pull request beside a push) aren't newer
# versions of this run: CI's concurrency group keeps them apart, so they don't supersede it.
MODE=--dry-run NEWER='{"id": 101, "event": "pull_request", "head_repository": {"full_name": "fork/r"}}' \
  case_ fork-with-same-branch-name "would re-run 1 job(s)" 0 "$ok_build"
MODE=--dry-run NEWER='{"id": 101, "event": "pull_request", "head_repository": {"full_name": "o/r"}}' \
  case_ other-event-same-branch "would re-run 1 job(s)" 0 "$ok_build"
MODE=--dry-run NEWER='{"id": 101, "event": "push", "head_repository": {"full_name": "o/r"}}' \
  case_ newer-push-same-repo "a newer run supersedes it" 0 "$ok_build"
MODE=--dry-run ATTEMPT=5 case_ attempts-used-up "attempt 5 of 5; giving up" 0 "$ok_build"
AFTER="$(job 1 build success 9)" case_ retries-until-a-runner-comes "no job was left without a runner" 1 "$ok_build"
AFTER="$ok_build" case_ stops-after-max-attempts "attempt 5 of 5; giving up" 4 "$ok_build"
NO_ANNOTATIONS=1 case_ api-failure-is-not-nothing-to-do "" fails "$ok_build"
NO_LATEST=1 MODE=--dry-run case_ api-failure-is-not-superseded "" fails "$ok_build"
# Someone else re-ran too, so the attempt jumps by two: still noticed as finished.
BUMP=2 AFTER="$(job 1 build success 9)" case_ attempt-jumps-by-two "no job was left without a runner" 1 "$ok_build"
BUMP=0 case_ rerun-that-never-starts-stops "" fails "$ok_build"
# Someone re-ran it during the wait and it failed for real: decided after the wait, so left alone.
DURING="$(job 1 build failure 7)" case_ failure-during-the-wait-is-left-alone 'job "build" ended failure' 0 "$ok_build"

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "rerun-unstarted: all cases passed"
