#!/usr/bin/env bash
set -uo pipefail

# Deterministic CI-failure classifier (LAB-5961). No agent/LLM call - this
# replaces the earlier Anthropic-backed classify-ci-failure.sh. Decides
# `regression` / `flake` / `infra` from: the triggering workflow_run's
# per-job conclusions (GitHub API), plus a log-pattern match on the failed
# job's log. Any ambiguity, API error, or unrecognised shape resolves to
# `regression` (fail OPEN to filing - a dropped ticket is worse than an
# occasional flake/infra ticket). The caller (ci-failure-monitor.yml's
# `classify` step) additionally treats a non-zero exit or an empty/
# unexpected stdout value the same way, so this script failing outright is
# itself covered by the same fail-open contract.

workflow_name="${1:-CI}"
run_url="${2:-}"
run_id="${3:-}"
reason_file="${4:-}"

write_reason() {
  echo "[classify-ci-failure] $1" >&2
  if [[ -n "$reason_file" ]]; then
    echo "$1" > "$reason_file"
  fi
}

case "${FORCE_CLASSIFY_FAILURE:-}" in
  exit_nonzero)
    echo "[classify-ci-failure] FORCE_CLASSIFY_FAILURE=exit_nonzero set - simulating a hard failure for fail-open demonstration" >&2
    exit 1
    ;;
  empty_output)
    echo "[classify-ci-failure] FORCE_CLASSIFY_FAILURE=empty_output set - simulating an empty/unknown verdict for fail-open demonstration" >&2
    echo ""
    exit 0
    ;;
esac

jobs_json="{}"
if [[ -n "$run_id" && -n "${GITHUB_REPOSITORY:-}" ]]; then
  jobs_json=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}/jobs" 2>/dev/null || echo "{}")
fi

total=$(echo "$jobs_json" | jq -r '[.jobs[]?] | length' 2>/dev/null || echo 0)
skipped=$(echo "$jobs_json" | jq -r '[.jobs[]? | select(.conclusion=="skipped")] | length' 2>/dev/null || echo 0)
failed=$(echo "$jobs_json" | jq -r '[.jobs[]? | select(.conclusion=="failure")] | length' 2>/dev/null || echo 0)
job_summary=$(echo "$jobs_json" | jq -r '[.jobs[]? | "\(.name)=\(.conclusion)"] | join(", ")' 2>/dev/null || echo "")

echo "[classify-ci-failure] per-job conclusions: ${job_summary:-(none fetched)}" >&2

# Known false-signal shape #1: every job in the run reports `skipped` (e.g.
# a `closed`-event run whose jobs are gated `if: github.event.action !=
# 'closed'`, so nothing actually executed). Nothing ran, so there is
# nothing to regress - classify infra/non-regression rather than filing.
if [[ "$total" -gt 0 && "$skipped" -eq "$total" ]]; then
  write_reason "class=infra reason=\"all $total job(s) report skipped - no job actually executed (closed-event/all-skipped shape)\" per-job=[${job_summary}]"
  echo "infra"
  exit 0
fi

# Known false-signal shape #2: a required job reports `skipped` while no
# job reports an outright `failure`. A skipped required job must NOT be
# silently read as a pass (the required-checks-aggregator trap) - but it is
# also not proof of a flake, so this falls through to the log-pattern check
# below rather than being guessed as `flake`.
if [[ "$failed" -eq 0 && "$skipped" -gt 0 ]]; then
  write_reason "class=regression reason=\"$skipped job(s) report skipped with 0 reporting failure - not treating a skipped job as a pass\" per-job=[${job_summary}]"
  echo "regression"
  exit 0
fi

failed_log=""
if [[ -n "$run_id" && -n "${GITHUB_REPOSITORY:-}" ]]; then
  failed_log=$(gh run view "$run_id" --repo "${GITHUB_REPOSITORY}" --log-failed 2>/dev/null || echo "")
fi

infra_pattern='lost communication with the server|No space left on device|runner has received a shutdown signal|Failed to connect to GitHub|503 Service Unavailable|Could not connect to the endpoint URL|runner.*went offline|docker: failed to register layer'
flake_pattern='known flaky|FLAKY_TEST|retrying flaky test|ECONNRESET|socket hang up|ETIMEDOUT'

if [[ -n "$failed_log" ]] && echo "$failed_log" | grep -qiE "$infra_pattern"; then
  write_reason "class=infra reason=\"failed-job log matched a known infra-failure pattern\" workflow=${workflow_name} run=${run_url}"
  echo "infra"
  exit 0
fi

if [[ -n "$failed_log" ]] && echo "$failed_log" | grep -qiE "$flake_pattern"; then
  write_reason "class=flake reason=\"failed-job log matched a known flaky-test pattern\" workflow=${workflow_name} run=${run_url}"
  echo "flake"
  exit 0
fi

write_reason "class=regression reason=\"no flake/infra signal matched - defaulting to regression (fail open)\" workflow=${workflow_name} run=${run_url}"
echo "regression"
