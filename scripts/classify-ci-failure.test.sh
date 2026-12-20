#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$script_dir/classify-ci-failure.sh"

fail=0

assert_eq() {
  local actual="$1" expected="$2" msg="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: $msg"
    echo "  expected: $expected"
    echo "  got: $actual"
    fail=1
  else
    echo "PASS: $msg"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    echo "FAIL: $msg"
    echo "  expected to contain: $needle"
    echo "  got: $haystack"
    fail=1
  else
    echo "PASS: $msg"
  fi
}

mock_bin="$(mktemp -d)"
out_dir="$(mktemp -d)"
trap 'rm -rf "$mock_bin" "$out_dir"' EXIT

mock_gh() {
  local jobs_payload="$1"
  cat > "$mock_bin/gh" <<EOF
#!/usr/bin/env bash
cat <<'JOBS'
${jobs_payload}
JOBS
EOF
  chmod +x "$mock_bin/gh"
}

# Case 1: github-auth.md false signal #1 - a `closed`-event run. No jobs
# API call should even be needed; classifies infra on event alone.
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "123" "closed" "Develop CI" "https://x/run/123" 2>&1)
class=$(echo "$output" | tail -1)
assert_eq "$class" "infra" "closed-event run classifies as infra"
assert_contains "$output" "closed" "closed-event reason is printed to the log"

# Case 2: github-auth.md false signal #2 - per-job conclusions are ALL
# skipped (the all-skipped-required-jobs artifact), conclusion==failure at
# the run level but no job actually failed.
mock_gh '{"jobs":[{"name":"build","conclusion":"skipped","steps":[]},{"name":"test","conclusion":"skipped","steps":[]}]}'
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "124" "push" "Develop CI" "https://x/run/124" 2>&1)
class=$(echo "$output" | tail -1)
assert_eq "$class" "infra" "all-skipped per-job conclusions (no real failure) classifies as infra, not a pass"

# Case 3: a genuinely failed job with no known flake/infra pattern in its
# failed step name classifies as regression (default-to-file on ambiguity).
mock_gh '{"jobs":[{"name":"unit-tests","conclusion":"failure","steps":[{"name":"run tests","conclusion":"failure"}]}]}'
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "125" "push" "Develop CI" "https://x/run/125" 2>&1)
class=$(echo "$output" | tail -1)
assert_eq "$class" "regression" "an unmatched genuine failure defaults to regression"

# Case 4: a failed step name matching a known flake pattern classifies flake.
mock_gh '{"jobs":[{"name":"e2e","conclusion":"failure","steps":[{"name":"connect to test DB (ECONNRESET)","conclusion":"failure"}]}]}'
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "126" "push" "Develop CI" "https://x/run/126" 2>&1)
class=$(echo "$output" | tail -1)
assert_eq "$class" "flake" "a failed step matching a flake pattern classifies as flake"

# Case 5: a failed step name matching a known infra pattern classifies infra.
mock_gh '{"jobs":[{"name":"build","conclusion":"failure","steps":[{"name":"docker build (no space left on device)","conclusion":"failure"}]}]}'
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "127" "push" "Develop CI" "https://x/run/127" 2>&1)
class=$(echo "$output" | tail -1)
assert_eq "$class" "infra" "a failed step matching an infra pattern classifies as infra"

# Case 6: fail-open on a jobs-API fetch failure (gh exits non-zero / empty
# output) - script itself still exits 0 and defaults to regression (file).
cat > "$mock_bin/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$mock_bin/gh"
set +e
output=$(PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "128" "push" "Develop CI" "https://x/run/128" 2>&1)
status=$?
set -e
assert_eq "$status" "0" "script itself exits 0 even when the jobs API call fails"
class=$(echo "$output" | tail -1)
assert_eq "$class" "regression" "a jobs-API fetch failure defaults to regression (fail open to filing)"

# Case 7: GITHUB_OUTPUT is written with class + reason, matching what the
# workflow step reads via steps.classify.outputs.*.
mock_gh '{"jobs":[{"name":"unit-tests","conclusion":"failure","steps":[{"name":"run tests","conclusion":"failure"}]}]}'
gh_output_file="$out_dir/github_output"
: > "$gh_output_file"
PATH="$mock_bin:$PATH" GITHUB_REPOSITORY="PeterChauYEG/labone-actions" GITHUB_OUTPUT="$gh_output_file" \
  bash "$script" "129" "push" "Develop CI" "https://x/run/129" > /dev/null
assert_contains "$(cat "$gh_output_file")" "class=regression" "GITHUB_OUTPUT gets a class= line"
assert_contains "$(cat "$gh_output_file")" "reason=" "GITHUB_OUTPUT gets a reason= line"

if [[ "$fail" -eq 0 ]]; then
  echo "RESULT: all classify-ci-failure.sh checks passed"
else
  echo "RESULT: one or more classify-ci-failure.sh checks FAILED"
fi
exit "$fail"
