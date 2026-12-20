# shellcheck shell=bash
# Shared read-only helpers for pr-review and pr-shepherd scripts.
# Intended to be sourced by Bash scripts (`set -euo pipefail`).

_pr_common_timeout_gh() {
    local network_timeout="${PR_SHEPHERD_NETWORK_TIMEOUT:-${PR_REVIEW_NETWORK_TIMEOUT:-90s}}"
    local gh_bin="${PR_COMMON_GH_BIN:-gh}"
    timeout --kill-after=15s "$network_timeout" "$gh_bin" "$@"
}

_pr_common_check_mode() {
    local path="$1" mode
    if [[ -z "$path" || -L "$path" || ! -f "$path" ]]; then
        printf 'pr-common: config file missing or not a regular file: %s\n' "${path:-<empty>}" >&2
        return 1
    fi
    mode=$(stat -c %a -- "$path" 2>/dev/null || printf 'unknown')
    if [[ "$mode" != "600" && "$mode" != "0600" && "$mode" != "400" && "$mode" != "0400" ]]; then
        printf 'pr-common: %s must have mode 600 or 400 (got %s)\n' "$path" "$mode" >&2
        return 1
    fi
    return 0
}

_pr_common_expand_home() {
    local value="$1"
    # shellcheck disable=SC2016 # Intentionally match and strip literal $HOME prefix.
    if [[ "$value" == '$HOME' ]]; then
        printf '%s\n' "$HOME"
    elif [[ "$value" == '$HOME/'* ]]; then
        printf '%s/%s\n' "$HOME" "${value#'$HOME/'}"
    else
        printf '%s\n' "$value"
    fi
}

_pr_common_hmac_sha256_file() {
    local payload_file="$1"
    if [[ -z "${PR_SHEPHERD_WEBHOOK_SECRET:-}" ]]; then
        printf 'pr-common: PR_SHEPHERD_WEBHOOK_SECRET is not set\n' >&2
        return 1
    fi
    if [[ ! -f "$payload_file" ]]; then
        printf 'pr-common: payload file does not exist: %s\n' "$payload_file" >&2
        return 1
    fi
    python3 - "$payload_file" <<'PY'
import hashlib
import hmac
import os
from pathlib import Path
import sys

secret = os.environ.get("PR_SHEPHERD_WEBHOOK_SECRET", "")
if not secret:
    sys.exit(1)
data = Path(sys.argv[1]).read_bytes()
print(hmac.new(secret.encode("utf-8"), data, hashlib.sha256).hexdigest())
PY
}

# Fetch all review threads for a PR with pagination on both threads and comments.
# Outputs a JSON array of thread objects:
# [{id, isResolved, rootAuthor, latestComment: {databaseId, createdAt, authorLogin, authorAssociation}}]
_pr_common_review_threads_graphql() {
    local repo="$1" number="$2"
    local owner="${repo%%/*}" name="${repo#*/}"
    local thread_query comments_query pages_json merged_json
    local thread_id cursor page_json last_comment
    local -A seen_cursors=()

    # shellcheck disable=SC2016 # GitHub expands these GraphQL variables.
    thread_query='query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          reviewThreads(first: 100, after: $endCursor) {
            nodes {
              id
              isResolved
              comments(first: 100) {
                nodes { databaseId createdAt author { login } authorAssociation }
                commentsPageInfo: pageInfo { hasNextPage endCursor }
              }
            }
            pageInfo { hasNextPage endCursor }
          }
        }
      }
    }'

    # shellcheck disable=SC2016 # GitHub expands these GraphQL variables.
    comments_query='query($threadId: ID!, $cursor: String!) {
      node(id: $threadId) {
        ... on PullRequestReviewThread {
          comments(first: 100, after: $cursor) {
            nodes { databaseId createdAt author { login } authorAssociation }
            pageInfo { hasNextPage endCursor }
          }
        }
      }
    }'

    pages_json=$(_pr_common_timeout_gh api graphql --paginate -f query="$thread_query" \
        -F owner="$owner" -F name="$name" -F number="$number") || return 1

    merged_json=$(jq -cs '
        [ .[] | .data.repository.pullRequest.reviewThreads.nodes[]? | {
            id: (.id // ""),
            isResolved: (.isResolved // false),
            rootAuthor: (.comments.nodes[0].author.login // ""),
            latestComment: ((.comments.nodes | last) // null | if . == null then null else {
                databaseId: (.databaseId // 0),
                createdAt: (.createdAt // ""),
                authorLogin: (.author.login // ""),
                authorAssociation: (.authorAssociation // "NONE")
            } end),
            hasNextComments: (.comments.commentsPageInfo.hasNextPage // false),
            nextCommentsCursor: (.comments.commentsPageInfo.endCursor // "")
        } ]
    ' <<<"$pages_json") || return 1

    while IFS=$'\t' read -r thread_id cursor; do
        [[ -n "$thread_id" ]] || continue
        seen_cursors=()
        last_comment="null"
        while [[ -n "$cursor" ]]; do
            if [[ -n "${seen_cursors[$cursor]:-}" ]]; then
                printf 'pr-common: repeated review thread comment cursor for %s\n' "$thread_id" >&2
                return 1
            fi
            seen_cursors["$cursor"]=1
            page_json=$(_pr_common_timeout_gh api graphql -f query="$comments_query" \
                -f threadId="$thread_id" -f cursor="$cursor") || return 1
            last_comment=$(jq -c '
                (.data.node.comments.nodes | last) // null | if . == null then null else {
                    databaseId: (.databaseId // 0),
                    createdAt: (.createdAt // ""),
                    authorLogin: (.author.login // ""),
                    authorAssociation: (.authorAssociation // "NONE")
                } end
            ' <<<"$page_json") || return 1
            if [[ "$last_comment" != "null" ]]; then
                merged_json=$(jq -c --arg tid "$thread_id" --argjson lc "$last_comment" '
                    map(if .id == $tid then .latestComment = $lc else . end)
                ' <<<"$merged_json") || return 1
            fi
            cursor=$(jq -r 'if (.data.node.comments.pageInfo.hasNextPage // false) then (.data.node.comments.pageInfo.endCursor // "") else "" end' <<<"$page_json") || return 1
        done
    done < <(jq -r '.[] | select(.hasNextComments == true and (.nextCommentsCursor != "")) | [.id, .nextCommentsCursor] | @tsv' <<<"$merged_json")

    jq -c 'map({id, isResolved, rootAuthor, latestComment})' <<<"$merged_json"
}
