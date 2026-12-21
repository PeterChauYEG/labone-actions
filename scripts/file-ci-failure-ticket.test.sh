#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$script_dir/file-ci-failure-ticket.sh"

fail=0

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
trap 'rm -rf "$mock_bin"' EXIT

output=$(unset LINEAR_API_KEY; GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/1" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when LINEAR_API_KEY unset" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: LINEAR_API_KEY not set" "warns and skips when LINEAR_API_KEY unset"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
payload=""
for arg in "$@"; do
  if [[ "$arg" == "@-" ]]; then
    payload="$(cat)"
    break
  fi
done
haystack="$*$payload"
echo "$haystack" >> "$MOCK_LOG"
if [[ "$haystack" == *"commentCreate"* || "$haystack" == *"issueId"* ]]; then
  echo '{"data":{"commentCreate":{"success":true}}}'
  exit 0
fi
echo '{"data":{"issues":{"nodes":[{"id":"abc-123","identifier":"LAB-999","url":"https://linear.app/x/LAB-999"}]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/1" 2>&1)
assert_contains "$output" "existing ticket LAB-999 — commenting instead of creating a duplicate" "dedups against existing ticket regardless of state"
if grep -q 'ci-failure-key: ci-failure:labone-actions:CI' "$log_file"; then
  echo "PASS: dedup search matches on the stable ci-failure-key marker in the description"
else
  echo "FAIL: dedup search matches on the stable ci-failure-key marker in the description"
  fail=1
fi
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
payload=""
for arg in "$@"; do
  if [[ "$arg" == "@-" ]]; then
    payload="$(cat)"
    break
  fi
done
haystack="$*$payload"
echo "$haystack" >> "$MOCK_LOG"
if [[ "$haystack" == *"commentCreate"* || "$haystack" == *"issueId"* ]]; then
  echo '{"data":{"commentCreate":{"success":true}}}'
  exit 0
fi
echo '{"data":{"issues":{"nodes":[{"id":"done-456","identifier":"LAB-998","url":"https://linear.app/x/LAB-998","state":{"type":"completed"}}]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/1" 2>&1)
assert_contains "$output" "existing ticket LAB-998 — commenting instead of creating a duplicate" "dedups against a Done ticket by commenting instead of creating a duplicate"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
payload=""
for arg in "$@"; do
  if [[ "$arg" == "@-" ]]; then
    payload="$(cat)"
    break
  fi
done
haystack="$*$payload"
echo "$haystack" >> "$MOCK_LOG"
if [[ "$haystack" == *"issueCreate"* ]]; then
  echo '{"data":{"issueCreate":{"success":true,"issue":{"identifier":"LAB-1000","url":"https://linear.app/x/LAB-1000"}}}}'
  exit 0
fi
if [[ "$haystack" == *"workflowStates"* ]]; then
  echo '{"data":{"workflowStates":{"nodes":[{"id":"state-1"}]}}}'
  exit 0
fi
if [[ "$haystack" == *"teams"* ]]; then
  echo '{"data":{"teams":{"nodes":[{"id":"team-1"}]}}}'
  exit 0
fi
echo '{"data":{"issues":{"nodes":[]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/2" 2>&1)
assert_contains "$output" "created LAB-1000" "creates a new ticket when none exists"
if grep -q '"priority": *1' "$log_file"; then
  echo "PASS: new ticket is filed at Urgent (priority 1)"
else
  echo "FAIL: new ticket is filed at Urgent (priority 1)"
  fail=1
fi
if grep -q 'ci-failure-key: ci-failure:labone-actions:CI' "$log_file"; then
  echo "PASS: new ticket description embeds the ci-failure-key marker"
else
  echo "FAIL: new ticket description embeds the ci-failure-key marker"
  fail=1
fi
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
exit 7
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/3" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup curl call fails" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup failed" "warns when the dedup lookup curl call fails"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo 'not json at all'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/4" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup response is not JSON" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup returned a non-JSON response" "warns when the dedup lookup response is not JSON"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo '{"errors":[{"message":"boom"}]}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/5" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup returns GraphQL errors" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup returned GraphQL errors" "warns when the dedup lookup returns GraphQL errors"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo '{"data":{"issues":{"nodes":"not-an-array"}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/6" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when .data.issues.nodes is not an array" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup response had no .data.issues.nodes array" "warns when .data.issues.nodes is not an array"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
payload=""
for arg in "$@"; do
  if [[ "$arg" == "@-" ]]; then
    payload="$(cat)"
    break
  fi
done
haystack="$*$payload"
echo "$haystack" >> "$MOCK_LOG"
if [[ "$haystack" == *"commentCreate"* || "$haystack" == *"issueId"* ]]; then
  echo '{"data":{"commentCreate":{"success":true}}}'
  exit 0
fi
echo '{"data":{"issues":{"nodes":[
  {"id":"canceled-1","identifier":"LAB-700","url":"https://linear.app/x/LAB-700","state":{"type":"canceled"}},
  {"id":"open-1","identifier":"LAB-701","url":"https://linear.app/x/LAB-701","state":{"type":"started"}}
]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" \
  bash "$script" "CI" "https://x/run/7" 2>&1)
assert_contains "$output" "existing ticket LAB-701" "a canceled ticket is treated as terminal, open ticket is preferred"
rm -f "$log_file"

if [[ $fail -ne 0 ]]; then
  echo "One or more tests FAILED"
  exit 1
fi
echo "All file-ci-failure-ticket.sh tests passed"
