#!/usr/bin/env bash
set -euo pipefail

# Deterministic CI-failure classifier (LAB-5961).
#
# Decides regression / flake / infra from workflow-run + per-job conclusions
# plus a log-pattern match over failed step names - no agent call. Always
# exits 0 and always prints a `class=<value>` line; any ambiguity resolves to
# `regression` (ci-failure-monitor.yml's own `if:` conditions additionally
# fail OPEN on a non-zero exit or an empty/unknown class - see that file's
# header comment - so a bug in this script can never silently drop a real
# ticket).
#
# Usage: classify-ci-failure.sh <run_id> <event> <workflow_name> <run_url>
# Env:   GH_TOKEN, GITHUB_REPOSITORY

run_id="${1:-}"
event="${2:-}"
workflow_name="${3:-CI}"
run_url="${4:-}"

emit() {
  local class="$1" reason="$2"
  echo "[classify-ci-failure] class=${class} reason=${reason}"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "class=${class}" >> "$GITHUB_OUTPUT"
    echo "reason=${reason}" >> "$GITHUB_OUTPUT"
  fi
  echo "$class"
}

# A `closed` event (a PR closed mid-CI) is a known github-auth.md false
# signal: the run's jobs are typically all `skipped`, not a real failure.
if [[ "$event" == "closed" ]]; then
  emit "infra" "triggering event was 'closed' (PR closed mid-CI) - not a real failure"
  exit 0
fi

if [[ -z "$run_id" || -z "${GITHUB_REPOSITORY:-}" ]]; then
  emit "regression" "missing run_id or GITHUB_REPOSITORY - cannot evaluate, defaulting to file"
  exit 0
fi

jobs_json=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}/jobs" 2>/dev/null || echo "")

if [[ -z "$jobs_json" ]]; then
  emit "regression" "could not fetch per-job conclusions for run ${run_id} - defaulting to file"
  exit 0
fi

# Per-job conclusions, exactly as reported by the API - a `skipped` job is
# counted as skipped, never folded into "passed" (the second github-auth.md
# false signal: a required job reporting `skipped` is not a pass).
failed_count=$(echo "$jobs_json" | jq -r '[.jobs[]? | select(.conclusion == "failure")] | length')
total_count=$(echo "$jobs_json" | jq -r '[.jobs[]?] | length')

if [[ "$total_count" -eq 0 || "$failed_count" -eq 0 ]]; then
  emit "infra" "no job reported conclusion=failure (${total_count} jobs, all skipped/cancelled/neutral) - run-level artifact, not a real failure"
  exit 0
fi

failed_step_names=$(echo "$jobs_json" | jq -r '
  [.jobs[]? | select(.conclusion == "failure") | .steps[]? | select(.conclusion == "failure") | .name] | join("\n")
')

infra_pattern='no space left on device|disk full|runner has received a shutdown signal|lost communication with the server|self-hosted runner.*(offline|lost)|docker.*daemon.*not running|out of memory|cannot allocate memory'
flake_pattern='timed? ?out|ETIMEDOUT|ECONNRESET|connection reset|could not resolve host|network is unreachable|rate limit|too many requests|\b429\b|\b503\b|\b502\b|temporarily unavailable|flaky'

lower_steps=$(echo "$failed_step_names" | tr '[:upper:]' '[:lower:]')

if echo "$lower_steps" | grep -qiE "$infra_pattern"; then
  matched=$(echo "$failed_step_names" | grep -iE "$infra_pattern" | head -1)
  emit "infra" "failed step name matched an infra pattern: ${matched}"
  exit 0
fi

if echo "$lower_steps" | grep -qiE "$flake_pattern"; then
  matched=$(echo "$failed_step_names" | grep -iE "$flake_pattern" | head -1)
  emit "flake" "failed step name matched a flake pattern: ${matched}"
  exit 0
fi

emit "regression" "failed step(s) [$(echo "$failed_step_names" | paste -sd, -)] matched no known flake/infra pattern - treating as a genuine failure (run: ${run_url:-$workflow_name})"
