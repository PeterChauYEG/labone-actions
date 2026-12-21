#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$script_dir/file-linear-ticket.sh"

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

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "FAIL: $msg"
    echo "  expected NOT to contain: $needle"
    echo "  got: $haystack"
    fail=1
  else
    echo "PASS: $msg"
  fi
}

mock_bin="$(mktemp -d)"
trap 'rm -rf "$mock_bin"' EXIT

output=$(unset LINEAR_API_KEY; GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=1 PR_URL="https://x" RUN_URL="https://y" \
  bash "$script" actionlint 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when LINEAR_API_KEY unset" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: LINEAR_API_KEY not set" "warns and skips when LINEAR_API_KEY unset"

cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == *"commentCreate"* || "$arg" == *"issueId"* ]]; then
    echo '{"data":{"commentCreate":{"success":true}}}'
    echo "COMMENT_CALLED" >> "$MOCK_LOG"
    exit 0
  fi
  if [[ "$arg" == *"teams"* || "$arg" == *"workflowStates"* ]]; then
    echo "TEAM_OR_STATE_LOOKUP_CALLED" >> "$MOCK_LOG"
  fi
done
echo '{"data":{"issues":{"nodes":[{"id":"abc-123","identifier":"LAB-999","url":"https://linear.app/x/LAB-999","createdAt":"2024-01-01T00:00:00.000Z","state":{"type":"started"}}]}}}'
EOF
chmod +x "$mock_bin/curl"

log_file="$(mktemp)"
output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=42 PR_URL="https://x/pr/42" RUN_URL="https://x/run/1" \
  bash "$script" actionlint 2>&1)
assert_contains "$output" "existing ticket LAB-999" "dedups against existing open ticket"
assert_contains "$(cat "$log_file")" "COMMENT_CALLED" "posts a comment instead of creating a duplicate"
assert_not_contains "$(cat "$log_file")" "TEAM_OR_STATE_LOOKUP_CALLED" "lazy lookup: team/state are never resolved on the dedup-only path"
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
echo '{"data":{"issues":{"nodes":[{"id":"abc-123","identifier":"LAB-999","url":"https://linear.app/x/LAB-999","createdAt":"2024-01-01T00:00:00.000Z"}]}}}'
EOF
chmod +x "$mock_bin/curl"

PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=1 PR_URL="https://x/pr/1" RUN_URL="https://x/run/1" \
  bash "$script" actionlint > /dev/null 2>&1
title_pr1=$(grep -o '"titlePrefix": *"[^"]*"' "$log_file" | head -1 || true)

: > "$log_file"
PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=999 PR_URL="https://x/pr/999" RUN_URL="https://x/run/2" \
  bash "$script" actionlint > /dev/null 2>&1
title_pr999=$(grep -o '"titlePrefix": *"[^"]*"' "$log_file" | head -1 || true)

if [[ "$title_pr1" == "$title_pr999" && -n "$title_pr1" ]]; then
  echo "PASS: dedup search title prefix is identical across different PR numbers ($title_pr1)"
else
  echo "FAIL: dedup search title prefix differs across PR numbers"
  echo "  PR #1:   $title_pr1"
  echo "  PR #999: $title_pr999"
  fail=1
fi
assert_contains "$title_pr1" "actionlint: labone-actions" "dedup search title prefix omits PR number"
if grep -q 'nin.*completed.*cancelled.*duplicate' "$log_file"; then
  echo "FAIL: dedup search must not filter out any ticket state"
  fail=1
else
  echo "PASS: dedup search does not filter out any ticket state"
fi
rm -f "$log_file"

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

output=$(PATH="$mock_bin:$PATH" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=7 PR_URL="https://x/pr/7" RUN_URL="https://x/run/2" \
  bash "$script" actionlint 2>&1)
assert_contains "$output" "created LAB-1000" "creates a new ticket when none exists"

groups_file="$(mktemp)"
cat > "$groups_file" <<'EOF'
[
  {"scope": "core", "description": "core findings"},
  {"scope": "misc", "description": "misc findings"}
]
EOF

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
  echo '{"data":{"issueCreate":{"success":true,"issue":{"identifier":"LAB-2000","url":"https://linear.app/x/LAB-2000"}}}}'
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
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=9 PR_URL="https://x/pr/9" RUN_URL="https://x/run/3" \
  bash "$script" duplicate-code /dev/null "$groups_file" 2>&1)
assert_contains "$output" "has 2 group(s)" "grouped mode: reports the group count"
assert_contains "$(cat "$log_file")" 'duplicate-code: labone-actions core' "grouped mode: files a ticket titled with the core scope"
assert_contains "$(cat "$log_file")" 'duplicate-code: labone-actions misc' "grouped mode: files a ticket titled with the misc scope"
rm -f "$log_file" "$groups_file"

empty_groups_file="$(mktemp)"
echo '[]' > "$empty_groups_file"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo '{"data":{"issues":{"nodes":[{"id":"abc-123","identifier":"LAB-999","url":"https://linear.app/x/LAB-999","createdAt":"2024-01-01T00:00:00.000Z","state":{"type":"started"}}]}}}'
EOF
chmod +x "$mock_bin/curl"
output=$(PATH="$mock_bin:$PATH" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=10 PR_URL="https://x/pr/10" RUN_URL="https://x/run/4" \
  bash "$script" duplicate-code /dev/null "$empty_groups_file" 2>&1)
assert_contains "$output" "existing ticket LAB-999" "empty groups array falls back to flat mode"
rm -f "$empty_groups_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == *"commentCreate"* || "$arg" == *"issueId"* ]]; then
    echo '{"data":{"commentCreate":{"success":true}}}'
    echo "COMMENT_CALLED" >> "$MOCK_LOG"
    exit 0
  fi
  if [[ "$arg" == *"teams"* || "$arg" == *"workflowStates"* ]]; then
    echo "TEAM_OR_STATE_LOOKUP_CALLED" >> "$MOCK_LOG"
  fi
done
echo '{"data":{"issues":{"nodes":[{"id":"done-123","identifier":"LAB-800","url":"https://linear.app/x/LAB-800","createdAt":"2024-01-01T00:00:00.000Z","state":{"type":"completed"}}]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=55 PR_URL="https://x/pr/55" RUN_URL="https://x/run/6" \
  bash "$script" max-lines 2>&1)
assert_contains "$output" "existing ticket LAB-800" "a Done (completed) ticket still matches and suppresses creation"
assert_contains "$(cat "$log_file")" "COMMENT_CALLED" "comments on the Done ticket instead of filing a new duplicate"
assert_not_contains "$(cat "$log_file")" "TEAM_OR_STATE_LOOKUP_CALLED" "lazy lookup: team/state are never resolved when a Done ticket matches"
rm -f "$log_file"

ticket_ref_groups_file="$(mktemp)"
cat > "$ticket_ref_groups_file" <<'EOF'
[
  {"scope": "lab-4217-legacy", "description": "findings in the lab-4217-legacy package"}
]
EOF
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
  echo '{"data":{"issueCreate":{"success":true,"issue":{"identifier":"LAB-2001","url":"https://linear.app/x/LAB-2001"}}}}'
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
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=11 PR_URL="https://x/pr/11" RUN_URL="https://x/run/5" \
  bash "$script" duplicate-code /dev/null "$ticket_ref_groups_file" 2>&1)
created_title=$(grep -o '"title": *"[^"]*"' "$log_file" | head -1)
assert_not_contains "$created_title" "lab-4217" "a scope resembling a ticket ID is stripped from the created title"
assert_contains "$created_title" 'duplicate-code: labone-actions legacy' "the rest of the sanitized scope still makes it into the title"
assert_contains "$(cat "$log_file")" "lab-4217-legacy package" "description text is left alone, only the title is sanitized"
rm -f "$log_file" "$ticket_ref_groups_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
exit 7
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=20 PR_URL="https://x/pr/20" RUN_URL="https://x/run/7" \
  bash "$script" actionlint 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup curl call fails" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup failed" "warns when the dedup lookup curl call fails"
assert_not_contains "$output" "created " "does not create a ticket when the dedup lookup curl call fails"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo 'not json at all'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=21 PR_URL="https://x/pr/21" RUN_URL="https://x/run/8" \
  bash "$script" actionlint 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup response is not JSON" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup returned a non-JSON response" "warns when the dedup lookup response is not JSON"
assert_not_contains "$output" "created " "does not create a ticket when the dedup lookup response is not JSON"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo '{"errors":[{"message":"boom"}]}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=22 PR_URL="https://x/pr/22" RUN_URL="https://x/run/9" \
  bash "$script" actionlint 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when the dedup lookup returns GraphQL errors" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup returned GraphQL errors" "warns when the dedup lookup returns GraphQL errors"
assert_not_contains "$output" "created " "does not create a ticket when the dedup lookup returns GraphQL errors"
rm -f "$log_file"

log_file="$(mktemp)"
cat > "$mock_bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL_CALLED" >> "$MOCK_LOG"
echo '{"data":{"issues":{"nodes":"not-an-array"}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=23 PR_URL="https://x/pr/23" RUN_URL="https://x/run/10" \
  bash "$script" actionlint 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when .data.issues.nodes is not an array" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup response had no .data.issues.nodes array" "warns when .data.issues.nodes is not an array"
assert_not_contains "$output" "created " "does not create a ticket when .data.issues.nodes is not an array"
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
  echo "COMMENT_CALLED" >> "$MOCK_LOG"
  exit 0
fi
echo '{"data":{"issues":{"nodes":[
  {"id":"canceled-1","identifier":"LAB-700","url":"https://linear.app/x/LAB-700","createdAt":"2024-01-01T00:00:00.000Z","state":{"type":"canceled"}},
  {"id":"open-1","identifier":"LAB-701","url":"https://linear.app/x/LAB-701","createdAt":"2024-01-02T00:00:00.000Z","state":{"type":"started"}}
]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=24 PR_URL="https://x/pr/24" RUN_URL="https://x/run/11" \
  bash "$script" actionlint 2>&1)
assert_contains "$output" "existing ticket LAB-701" "a canceled ticket is treated as terminal, open ticket is preferred"
assert_not_contains "$output" "LAB-700 —" "the canceled ticket itself is never chosen"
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
echo '{"data":{"issues":{"nodes":[{"id":"canceled-2","identifier":"LAB-702","url":"https://linear.app/x/LAB-702","createdAt":"2024-01-01T00:00:00.000Z","state":{"type":"canceled"}}]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=25 PR_URL="https://x/pr/25" RUN_URL="https://x/run/12" \
  bash "$script" actionlint 2>&1)
assert_contains "$output" "existing ticket LAB-702" "falls back to the canceled ticket when no open ticket matches"
rm -f "$log_file"

multi_groups_file="$(mktemp)"
cat > "$multi_groups_file" <<'EOF'
[
  {"scope": "core", "description": "core findings"},
  {"scope": "misc", "description": "misc findings"}
]
EOF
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
  echo '{"data":{"issueCreate":{"success":true,"issue":{"identifier":"LAB-3000","url":"https://linear.app/x/LAB-3000"}}}}'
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
if [[ "$haystack" == *"duplicate-code: labone-actions core"* ]]; then
  exit 7
fi
echo '{"data":{"issues":{"nodes":[]}}}'
EOF
chmod +x "$mock_bin/curl"

output=$(PATH="$mock_bin:$PATH" MOCK_LOG="$log_file" LINEAR_API_KEY="fake" \
  GITHUB_REPOSITORY="PeterChauYEG/labone-actions" PR_NUMBER=26 PR_URL="https://x/pr/26" RUN_URL="https://x/run/13" \
  bash "$script" duplicate-code /dev/null "$multi_groups_file" 2>&1)
status=$?
[[ $status -eq 0 ]] && echo "PASS: exits 0 when one group's dedup lookup fails" || { echo "FAIL: expected exit 0, got $status"; fail=1; }
assert_contains "$output" "WARN: Linear dedup lookup failed" "warns for the group whose dedup lookup failed"
created_count=$(echo "$output" | grep -c "created LAB-3000" || true)
[[ "$created_count" -eq 1 ]] && echo "PASS: only the group with a working lookup is created, not the failed one" || { echo "FAIL: expected exactly 1 created ticket, got $created_count"; fail=1; }
assert_contains "$output" "created LAB-3000" "a later group still files a ticket after an earlier group's lookup fails"
rm -f "$log_file" "$multi_groups_file"

if [[ $fail -ne 0 ]]; then
  echo "One or more tests FAILED"
  exit 1
fi
echo "All file-linear-ticket.sh tests passed"
