#!/usr/bin/env bash
set -euo pipefail

workflow_name="${1:-CI}"
run_url="${2:-}"
report="${REPORT:-}"

CI_LABEL_ID="01f4906f-28d8-4ff9-b95c-a1d6de39d1ca"

if [[ -z "${LINEAR_API_KEY:-}" ]]; then
  echo "[file-ci-failure-ticket] WARN: LINEAR_API_KEY not set — skipping" >&2
  exit 0
fi

repo_name="${GITHUB_REPOSITORY#*/}"
title="🔴 CI failing on main: ${repo_name}"
ci_failure_key="ci-failure:${repo_name}:${workflow_name}"
ci_failure_marker="<!-- ci-failure-key: ${ci_failure_key} -->"

search_query=$(jq -n --arg descriptionContains "$ci_failure_marker" '{
  query: "query($descriptionContains: String!) { issues(filter: { team: { key: { eq: \"LAB\" } }, description: { contains: $descriptionContains } }, orderBy: updatedAt, first: 50) { nodes { id identifier url state { type } } } }",
  variables: { descriptionContains: $descriptionContains }
}')

search_curl_rc=0
search_response=$(curl -s --max-time 20 -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d "$search_query") || search_curl_rc=$?

if [[ "$search_curl_rc" -ne 0 ]]; then
  echo "[file-ci-failure-ticket] WARN: Linear dedup lookup failed (curl exit $search_curl_rc) — skipping ticket creation to avoid filing a duplicate" >&2
  exit 0
fi

if ! echo "$search_response" | jq -e . > /dev/null 2>&1; then
  echo "[file-ci-failure-ticket] WARN: Linear dedup lookup returned a non-JSON response — skipping ticket creation to avoid filing a duplicate" >&2
  exit 0
fi

search_errors=$(echo "$search_response" | jq -c '.errors? // empty')
if [[ -n "$search_errors" ]]; then
  echo "[file-ci-failure-ticket] WARN: Linear dedup lookup returned GraphQL errors: $search_errors — skipping ticket creation to avoid filing a duplicate" >&2
  exit 0
fi

if ! echo "$search_response" | jq -e '(.data.issues.nodes // empty) | type == "array"' > /dev/null 2>&1; then
  echo "[file-ci-failure-ticket] WARN: Linear dedup lookup response had no .data.issues.nodes array — skipping ticket creation to avoid filing a duplicate" >&2
  exit 0
fi

non_terminal_types='["completed", "cancelled", "canceled", "duplicate"]'

existing=$(echo "$search_response" | jq -r --argjson terminal "$non_terminal_types" '
  [.data.issues.nodes[]?] as $nodes
  | ($nodes | map(select(.state.type as $t | ($terminal | index($t)) | not)) | .[0]) // $nodes[0]
  // empty
')

existing_id=$(echo "$existing" | jq -r '.id // empty')
existing_identifier=$(echo "$existing" | jq -r '.identifier // empty')

if [[ -n "$existing_id" ]]; then
  echo "[file-ci-failure-ticket] existing ticket $existing_identifier — commenting instead of creating a duplicate"
  comment_body="Still failing: \`${workflow_name}\` on main as of ${run_url}."
  comment_json=$(jq -n --arg issueId "$existing_id" --arg body "$comment_body" \
    '{query:"mutation($issueId:String!,$body:String!){commentCreate(input:{issueId:$issueId,body:$body}){success}}", variables:{issueId:$issueId, body:$body}}')
  curl -s -X POST https://api.linear.app/graphql \
    -H "Authorization: $LINEAR_API_KEY" \
    -H "Content-Type: application/json" \
    -d "$comment_json" > /dev/null
  exit 0
fi

team_response=$(curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"query":"{ teams(filter: { key: { eq: \"LAB\" } }) { nodes { id } } }"}')
team_id=$(echo "$team_response" | jq -r '.data.teams.nodes[0].id // empty')

if [[ -z "$team_id" ]]; then
  echo "[file-ci-failure-ticket] ERROR: could not find LAB team" >&2
  exit 1
fi

states_response=$(curl -s -X POST https://api.linear.app/graphql \
  -H "Authorization: $LINEAR_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"query":"{ workflowStates(filter: { team: { key: { eq: \"LAB\" } }, name: { eq: \"Backlog\" } }) { nodes { id } } }"}')
state_id=$(echo "$states_response" | jq -r '.data.workflowStates.nodes[0].id // empty')

if [[ -z "$state_id" ]]; then
  echo "[file-ci-failure-ticket] ERROR: could not find Backlog state" >&2
  exit 1
fi

description="**Repository:** \`${repo_name}\`
**Workflow:** \`${workflow_name}\`
**Run:** ${run_url}
"

if [[ -n "$report" ]]; then
  description="${description}
### Details
${report}
"
fi

description="${description}
${ci_failure_marker}
"

# shellcheck disable=SC2016
mutation='mutation($teamId: String!, $title: String!, $description: String!, $stateId: String!, $priority: Int, $labelIds: [String!]) {
  issueCreate(input: {
    teamId: $teamId,
    title: $title,
    description: $description,
    stateId: $stateId,
    priority: $priority,
    labelIds: $labelIds
  }) {
    success
    issue { identifier url }
  }
}'

create_response=$(jq -n \
  --arg mutation "$mutation" \
  --arg teamId "$team_id" \
  --arg title "$title" \
  --arg description "$description" \
  --arg stateId "$state_id" \
  --arg ciLabelId "$CI_LABEL_ID" \
  '{
    query: $mutation,
    variables: {
      teamId: $teamId,
      title: $title,
      description: $description,
      stateId: $stateId,
      priority: 1,
      labelIds: [$ciLabelId]
    }
  }' | \
  curl -s -X POST https://api.linear.app/graphql \
    -H "Authorization: $LINEAR_API_KEY" \
    -H "Content-Type: application/json" \
    -d @-)

success=$(echo "$create_response" | jq -r '.data.issueCreate.success // false')

if [[ "$success" != "true" ]]; then
  echo "[file-ci-failure-ticket] ERROR: issueCreate failed: $(echo "$create_response" | jq -r '.errors[0].message // "unknown"')" >&2
  exit 1
fi

identifier=$(echo "$create_response" | jq -r '.data.issueCreate.issue.identifier')
url=$(echo "$create_response" | jq -r '.data.issueCreate.issue.url')
echo "[file-ci-failure-ticket] created $identifier: $url"
