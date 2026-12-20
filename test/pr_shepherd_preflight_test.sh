#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local got="$1" want="$2" msg="$3"
    [[ "$got" == "$want" ]] || fail "$msg (got='$got', want='$want')"
}

assert_contains() {
    local haystack="$1" needle="$2" msg="$3"
    grep -Fq -- "$needle" <<<"$haystack" || fail "$msg (missing: $needle)"
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="$3"
    ! grep -Fq -- "$needle" <<<"$haystack" || fail "$msg (unexpected: $needle)"
}

stub_bin="$test_dir/bin"
mkdir -p -- "$stub_bin"

# Fixture-driven gh stub.
cat >"$stub_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Check that PR_SHEPHERD_WEBHOOK_SECRET is never leaked into gh or curl child environments.
if [[ -n "${PR_SHEPHERD_WEBHOOK_SECRET:-}" ]]; then
    printf 'SECRET_LEAKED_TO_GH\n' >&2
    exit 99
fi
printf '%s\n' "$*" >>"$GH_LOG"

apply_jq() {
    local filter="$1"
    jq -r "$filter"
}

if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
    login="${GH_LOGIN:-thelarklan}"
    printf '{"login":"%s"}\n' "$login" | jq -r '.login'
    exit 0
fi

if [[ "${1:-}" == "search" && "${2:-}" == "prs" ]]; then
    if [[ "${GH_SEARCH_FAIL:-0}" == "1" ]]; then
        printf 'simulated search api error\n' >&2
        exit 1
    fi
    if [[ "${GH_SEARCH_CEILING:-0}" == "1" ]]; then
        python3 - <<'PY'
import json
print(json.dumps([
    {"number": i, "repository": {"nameWithOwner": "thelarklanlabs/pr-review"}, "author": {"login": "thelarklan"}, "isDraft": False}
    for i in range(1, 1001)
]))
PY
        exit 0
    fi
    cat "$FIXTURE_DIR/search.json"
    exit 0
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
    num="$3"
    repo=""
    shift 3
    while (($# > 0)); do
        if [[ "$1" == "--repo" ]]; then
            repo="$2"; shift 2
        else
            shift
        fi
    done
    key="${repo//\//__}__${num}"
    if [[ -f "$FIXTURE_DIR/pr_view_${key}.json" ]]; then
        cat "$FIXTURE_DIR/pr_view_${key}.json"
    else
        printf '{"state":"OPEN","labels":[{"name":"bot-shepherd"}]}\n'
    fi
    exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
    query=""
    owner=""
    name=""
    number=""
    cursor=""
    thread_id=""
    shift 2
    while (($# > 0)); do
        case "$1" in
            --paginate) shift ;;
            -f | -F)
                kv="$2"; shift 2
                case "$kv" in
                    query=*) query="${kv#query=}" ;;
                    owner=*) owner="${kv#owner=}" ;;
                    name=*) name="${kv#name=}" ;;
                    number=*) number="${kv#number=}" ;;
                    cursor=*) cursor="${kv#cursor=}" ;;
                    threadId=*) thread_id="${kv#threadId=}" ;;
                esac
                ;;
            *) shift ;;
        esac
    done
    if [[ "$query" == *"resolveReviewThread"* ]]; then
        printf 'RESOLVE %s\n' "$thread_id" >>"$GH_MUTATIONS"
        printf '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}\n'
        exit 0
    fi
    if [[ "$query" == *"statusCheckRollup"* ]]; then
        printf '%s\n' "$query" >"$FIXTURE_DIR/last_status_query.graphql"
        key="${owner}__${name}__${number}"
        if [[ -n "$cursor" && -f "$FIXTURE_DIR/gql_pr_${key}_${cursor}.json" ]]; then
            cat "$FIXTURE_DIR/gql_pr_${key}_${cursor}.json"
        elif [[ -f "$FIXTURE_DIR/gql_pr_${key}.json" ]]; then
            cat "$FIXTURE_DIR/gql_pr_${key}.json"
        else
            printf 'missing fixture gql_pr_%s.json\n' "$key" >&2
            exit 1
        fi
        exit 0
    fi
    if [[ "$query" == *"reviewThreads"* ]]; then
        key="${owner}__${name}__${number}"
        if [[ -f "$FIXTURE_DIR/gql_threads_${key}.json" ]]; then
            cat "$FIXTURE_DIR/gql_threads_${key}.json"
        else
            printf '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}\n'
        fi
        exit 0
    fi
    printf 'unexpected graphql query\n' >&2
    exit 1
fi

if [[ "${1:-}" == "api" ]]; then
    shift
    method="GET"
    endpoint=""
    body_args=()
    while (($# > 0)); do
        case "$1" in
            --paginate) shift ;;
            -X) method="$2"; shift 2 ;;
            -f | -F) body_args+=("$2"); shift 2 ;;
            *) endpoint="$1"; shift ;;
        esac
    done
    if [[ "$method" != "GET" ]]; then
        if [[ "${GH_FAIL_COMMENTS:-0}" == "1" && "$endpoint" == */comments ]]; then
            printf 'simulated comment POST failure\n' >&2
            exit 1
        fi
        printf '%s %s %s\n' "$method" "$endpoint" "${body_args[*]:-}" >>"$GH_MUTATIONS"
        printf '{}\n'
        exit 0
    fi
    if [[ "$endpoint" == */reviews* ]]; then
        path="${endpoint#/repos/}"
        repo="${path%%/pulls/*}"
        rest="${path#*/pulls/}"
        num="${rest%%/reviews*}"
        key="${repo//\//__}__${num}"
        if [[ -f "$FIXTURE_DIR/reviews_${key}.json" ]]; then
            cat "$FIXTURE_DIR/reviews_${key}.json"
        else
            printf '[]\n'
        fi
        exit 0
    fi
    if [[ "$endpoint" == */events* ]]; then
        path="${endpoint#/repos/}"
        repo="${path%%/issues/*}"
        rest="${path#*/issues/}"
        num="${rest%%/events*}"
        key="${repo//\//__}__${num}"
        if [[ -f "$FIXTURE_DIR/events_${key}.json" ]]; then
            cat "$FIXTURE_DIR/events_${key}.json"
        else
            printf '[]\n'
        fi
        exit 0
    fi
    if [[ "$endpoint" == */rules/branches/* ]]; then
        path="${endpoint#/repos/}"
        repo="${path%%/rules/*}"
        key="${repo//\//__}"
        if [[ -f "$FIXTURE_DIR/rules_${key}.json" ]]; then
            cat "$FIXTURE_DIR/rules_${key}.json"
        else
            printf '[]\n'
        fi
        exit 0
    fi
    printf '[]\n'
    exit 0
fi

printf 'unexpected gh args: %s\n' "$*" >&2
exit 1
EOF
chmod 0755 "$stub_bin/gh"

# Curl stub recording headers, raw body bytes, and full argv.
cat >"$stub_bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${PR_SHEPHERD_WEBHOOK_SECRET:-}" ]]; then
    printf 'SECRET_LEAKED_TO_CURL\n' >&2
    exit 99
fi
printf '%s\n' "$*" >>"$CURL_ARGV_LOG"
sig_hdr=""
body_path=""
while (($# > 0)); do
    case "$1" in
        -H)
            if [[ "$2" == X-PR-Shepherd-Signature:* ]]; then
                sig_hdr="$2"
            fi
            shift 2
            ;;
        --data-binary)
            body_path="${2#@}"
            shift 2
            ;;
        *) shift ;;
    esac
done
if [[ "${CURL_FAIL:-0}" == "1" ]]; then
    printf 'simulated webhook HTTP 500\n' >&2
    exit 22
fi
printf '%s\n' "$sig_hdr" >"$CURL_LAST_SIG"
cp -- "$body_path" "$CURL_LAST_BODY"
printf '1\n' >>"$CURL_COUNT_LOG"
printf '{"ok":true}\n'
EOF
chmod 0755 "$stub_bin/curl"

new_case() {
    local name="$1"
    CASE_DIR="$test_dir/case_${name}"
    FIXTURE_DIR="$CASE_DIR/fixtures"
    STATE_DIR="$CASE_DIR/state"
    WT_ROOT="$CASE_DIR/worktrees"
    BARE_DIR="$CASE_DIR/bare"
    CFG_FILE="$CASE_DIR/shepherd.env"
    GH_LOG="$CASE_DIR/gh.log"
    GH_MUTATIONS="$CASE_DIR/gh.mutations"
    CURL_ARGV_LOG="$CASE_DIR/curl.argv"
    CURL_LAST_SIG="$CASE_DIR/curl.sig"
    CURL_LAST_BODY="$CASE_DIR/curl.body"
    CURL_COUNT_LOG="$CASE_DIR/curl.count"

    mkdir -p -- "$FIXTURE_DIR" "$STATE_DIR/prs" "$STATE_DIR/preflight" "$STATE_DIR/locks" "$WT_ROOT" "$BARE_DIR"
    : >"$GH_LOG"; : >"$GH_MUTATIONS"; : >"$CURL_ARGV_LOG"; : >"$CURL_COUNT_LOG"
    cat >"$CFG_FILE" <<'EOF'
PR_SHEPHERD_WEBHOOK_URL="https://t3.example.invalid/webhook"
PR_SHEPHERD_WEBHOOK_SECRET="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
PR_SHEPHERD_HOME_OVEN_PROBE_CMD=""
EOF
    chmod 0600 "$CFG_FILE"
    printf '[]\n' >"$FIXTURE_DIR/search.json"
}

run_pf() {
    env \
        PR_COMMON_GH_BIN="$stub_bin/gh" \
        PR_SHEPHERD_CURL_BIN="$stub_bin/curl" \
        PR_SHEPHERD_STATE_DIR="$STATE_DIR" \
        PR_SHEPHERD_WORKTREE_ROOT="$WT_ROOT" \
        PR_SHEPHERD_BARE_CACHE_DIR="$BARE_DIR" \
        PR_SHEPHERD_CONFIG_FILE="$CFG_FILE" \
        FIXTURE_DIR="$FIXTURE_DIR" \
        GH_LOG="$GH_LOG" \
        GH_MUTATIONS="$GH_MUTATIONS" \
        CURL_ARGV_LOG="$CURL_ARGV_LOG" \
        CURL_LAST_SIG="$CURL_LAST_SIG" \
        CURL_LAST_BODY="$CURL_LAST_BODY" \
        CURL_COUNT_LOG="$CURL_COUNT_LOG" \
        "$project_dir/bin/pr-shepherd-preflight" "$@"
}

curl_calls() {
    wc -l <"$CURL_COUNT_LOG" | tr -d '[:space:]'
}

# Helper to build a standard GraphQL PR metadata fixture.
write_pr_fixture() {
    local key="$1" head="$2" merge_state="$3" author="$4" labels_json="$5" contexts_json="$6"
    local head_repo="${7:-thelarklanlabs/pr-review}" base_repo="${8:-thelarklanlabs/pr-review}" auto_merge="${9:-null}"
    local has_next="${10:-false}" end_cursor="${11:-null}" suffix="${12:-}"
    local out_file="$FIXTURE_DIR/gql_pr_${key}${suffix}.json"
    jq -n \
        --arg head "$head" \
        --arg ms "$merge_state" \
        --arg author "$author" \
        --arg hr "$head_repo" \
        --arg br "$base_repo" \
        --argjson labels "$labels_json" \
        --argjson ctx "$contexts_json" \
        --argjson am "$auto_merge" \
        --argjson hn "$has_next" \
        --argjson ec "$end_cursor" '
        {
          data: {
            repository: {
              pullRequest: {
                headRefOid: $head,
                baseRefName: "main",
                mergeStateStatus: $ms,
                headRepository: {nameWithOwner: $hr},
                baseRepository: {nameWithOwner: $br},
                autoMergeRequest: $am,
                author: {login: $author},
                labels: {nodes: ($labels | map({name: .}))},
                commits: {
                  nodes: [{
                    commit: {
                      statusCheckRollup: {
                        contexts: {
                          nodes: $ctx,
                          pageInfo: {hasNextPage: $hn, endCursor: $ec}
                        }
                      }
                    }
                  }]
                }
              }
            }
          }
        }' >"$out_file"
}

SHA1="1111111111111111111111111111111111111111"
SHA2="2222222222222222222222222222222222222222"
NOW_S=1800000000

# ==============================================================================
# Case 1: Idle exit (0 PRs -> triggered=0, 0 curl calls, state=OK)
# ==============================================================================
new_case idle
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "idle should make zero curl calls"
status_line=$(<"$STATE_DIR/preflight.status")
assert_contains "$status_line" "state=OK checked=0 triggered=0 resolved_threads=0 daily_ticks=0" "idle status mismatch"

# ==============================================================================
# Case 2: Mode 600/400 config enforcement (reject 644, accept 400)
# ==============================================================================
new_case cfg_mode
chmod 0644 "$CFG_FILE"
rc=0
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected 644 config to be rejected"
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=FAIL" "644 config should write state=FAIL"
chmod 0400 "$CFG_FILE"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=OK" "400 config should be accepted"

# ==============================================================================
# Case 3: Zero-LLM deterministic actions, GraphQL check pagination, feedback outcome,
#         shepherd-ready (never mutates prs/<key>.json), and --dry-run isolation.
# ==============================================================================
new_case deterministic
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":50,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
# Page 1: CheckRun verify (SUCCESS) + hasNextPage=true
write_pr_fixture "thelarklanlabs__pr-review__50" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]' \
    "thelarklanlabs/pr-review" "thelarklanlabs/pr-review" null true '"PAGE2"' ""
# Page 2: StatusContext lint (SUCCESS) + CheckRun bot-review-quorum (SUCCESS)
write_pr_fixture "thelarklanlabs__pr-review__50" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd"]' \
    '[{"__typename":"StatusContext","context":"lint","state":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]' \
    "thelarklanlabs/pr-review" "thelarklanlabs/pr-review" null false null "_PAGE2"
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__50.json" <<EOF
[
  {"id":1,"user":{"login":"larkbot-codex"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:00:00Z"},
  {"id":2,"user":{"login":"larkbot-claude"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:01:00Z"},
  {"id":3,"user":{"login":"larkbot-gemini"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:02:00Z"}
]
EOF
cat >"$FIXTURE_DIR/gql_threads_thelarklanlabs__pr-review__50.json" <<'EOF'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
  {"id":"T_BOT_1","isResolved":false,"comments":{"nodes":[{"databaseId":101,"createdAt":"2026-12-20T09:50:00Z","author":{"login":"larkbot-codex"},"authorAssociation":"COLLABORATOR"}],"commentsPageInfo":{"hasNextPage":false,"endCursor":null}}}
],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}
EOF
# Seed prs/<key>.json with a pushback entry; preflight MUST NOT mutate prs/<key>.json on shepherd-ready.
cat >"$STATE_DIR/prs/thelarklanlabs__pr-review__50.json" <<'EOF'
{"schema_version":1,"repo":"thelarklanlabs/pr-review","number":50,"pushbacks":{"thread:T_BOT_1":{"entry_id":"pb-001"}}}
EOF
before_prs=$(<"$STATE_DIR/prs/thelarklanlabs__pr-review__50.json")

# Dry-run first: zero mutations, zero curl calls, no status file created.
dry_out=$(PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf --dry-run)
assert_contains "$dry_out" "dry-run: POST label bot-review" "dry-run missing bot-review log"
assert_contains "$dry_out" "dry-run: resolveReviewThread T_BOT_1" "dry-run missing thread resolve log"
assert_contains "$dry_out" "dry-run: POST label shepherd-ready" "dry-run missing shepherd-ready log"
assert_eq "$(wc -l <"$GH_MUTATIONS" | tr -d '[:space:]')" "0" "dry-run performed GitHub mutations"
assert_eq "$(curl_calls)" "0" "dry-run called curl"
[[ ! -f "$STATE_DIR/preflight.status" ]] || fail "dry-run wrote preflight.status"

# Real run: applies bot-review, resolves bot thread, logs feedback outcome, applies shepherd-ready, zero curl.
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "deterministic ready PR should not dispatch LLM"
muts=$(<"$GH_MUTATIONS")
assert_contains "$muts" "POST /repos/thelarklanlabs/pr-review/issues/50/labels labels[]=bot-review" "missing bot-review add"
assert_contains "$muts" "RESOLVE T_BOT_1" "missing bot thread resolve"
assert_contains "$muts" "POST /repos/thelarklanlabs/pr-review/issues/50/labels labels[]=shepherd-ready" "missing shepherd-ready add"
assert_contains "$muts" "🤖 [pr-shepherd] Ready to merge" "missing robot summary comment"
assert_eq "$(<"$STATE_DIR/prs/thelarklanlabs__pr-review__50.json")" "$before_prs" "preflight mutated prs/<key>.json on shepherd-ready"
assert_eq "$(jq -r '.ready_head_sha' "$STATE_DIR/preflight/thelarklanlabs__pr-review__50.json")" "$SHA1" "preflight missing ready_head_sha"
assert_contains "$(<"$STATE_DIR/feedback-log.jsonl")" '"entry_id":"pb-001"' "missing feedback-log outcome"
assert_contains "$(<"$STATE_DIR/feedback-log.jsonl")" '"outcome":"bot_approved"' "missing bot_approved outcome"

# Validate GraphQL query shape.
gql_used=$(<"$FIXTURE_DIR/last_status_query.graphql")
assert_contains "$gql_used" "... on CheckRun" "GraphQL missing CheckRun fragment"
assert_contains "$gql_used" "... on StatusContext" "GraphQL missing StatusContext fragment"
# shellcheck disable=SC2016 # GraphQL variable literal.
assert_contains "$gql_used" 'isRequired(pullRequestNumber: $number)' "GraphQL missing isRequired argument"
assert_contains "$gql_used" "pageInfo { hasNextPage endCursor }" "GraphQL missing pagination fields"

# Human-opened thread must NEVER be resolved.
new_case human_thread
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":51,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__51" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]'
cat >"$FIXTURE_DIR/gql_threads_thelarklanlabs__pr-review__51.json" <<'EOF'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
  {"id":"T_HUMAN","isResolved":false,"comments":{"nodes":[{"databaseId":201,"createdAt":"2026-12-20T09:50:00Z","author":{"login":"thelarklan"},"authorAssociation":"OWNER"}],"commentsPageInfo":{"hasNextPage":false,"endCursor":null}}}
],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_not_contains "$(<"$GH_MUTATIONS")" "RESOLVE T_HUMAN" "human thread was resolved"
assert_not_contains "$(<"$GH_MUTATIONS")" "shepherd-ready" "PR with unresolved human thread got shepherd-ready"

# ==============================================================================
# Case 4: Quorum failure alone does NOT trigger ci_failure; real required check failure DOES.
#         Also verify byte-exact HMAC signature and no secret in argv.
# ==============================================================================
new_case quorum_vs_ci
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":52,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__52" "$SHA1" "BLOCKED" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true},{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]'
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "bot-review-quorum failure alone must not trigger ci_failure"

# Now fail a real required StatusContext check.
write_pr_fixture "thelarklanlabs__pr-review__52" "$SHA1" "BLOCKED" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true},{"__typename":"StatusContext","context":"ci/unit","state":"FAILURE","isRequired":true}]'
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "real required check failure must dispatch webhook"
assert_contains "$(<"$CURL_LAST_BODY")" '"ci_failure"' "missing ci_failure trigger"
assert_not_contains "$(<"$CURL_ARGV_LOG")" "0123456789abcdef0123456789abcdef" "webhook secret leaked in curl argv"

# Verify byte-exact HMAC signature.
python3 - "$CURL_LAST_BODY" "$CURL_LAST_SIG" <<'PY'
import hashlib, hmac
from pathlib import Path
import sys
body = Path(sys.argv[1]).read_bytes()
sig_hdr = Path(sys.argv[2]).read_text(encoding="utf-8").strip()
secret = b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
want = "X-PR-Shepherd-Signature: sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest()
assert sig_hdr == want, f"HMAC mismatch: {sig_hdr} != {want}"
PY

# ==============================================================================
# Case 5: Bot-authored PR label-actor check, awaiting_owner_approval handoff,
#         and owner-approval re-entry running BEFORE active needs-human skip.
# ==============================================================================
new_case bot_authored
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":53,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"larkbot-codex"},"isDraft":false}]
EOF
# Realistic BLOCKED mergeStateStatus while bot-review-quorum awaits owner approval.
write_pr_fixture "thelarklanlabs__pr-review__53" "$SHA1" "BLOCKED" "larkbot-codex" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true}]'
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__53.json" <<EOF
[
  {"id":1,"user":{"login":"larkbot-claude"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:01:00Z"},
  {"id":2,"user":{"login":"larkbot-gemini"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:02:00Z"}
]
EOF
# 5a: Bot applied bot-shepherd -> must skip completely.
cat >"$FIXTURE_DIR/events_thelarklanlabs__pr-review__53.json" <<'EOF'
[{"event":"labeled","label":{"name":"bot-shepherd"},"actor":{"login":"larkbot-codex"}}]
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "bot-labeled bot-authored PR must be skipped"
assert_eq "$(wc -l <"$GH_MUTATIONS" | tr -d '[:space:]')" "0" "bot-labeled PR must have zero mutations"

# 5b: Owner applied bot-shepherd -> deterministic awaiting_owner_approval + pending_handoff wake.
cat >"$FIXTURE_DIR/events_thelarklanlabs__pr-review__53.json" <<'EOF'
[{"event":"labeled","label":{"name":"bot-shepherd"},"actor":{"login":"thelarklan"}}]
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "awaiting_owner_approval should wake pending_handoff"
assert_contains "$(<"$GH_MUTATIONS")" "labels[]=needs-human" "missing needs-human label for owner approval"
assert_contains "$(<"$CURL_LAST_BODY")" '"pending_handoff"' "missing pending_handoff trigger"
assert_eq "$(jq -r '.preflight_handoff_reason' "$STATE_DIR/preflight/thelarklanlabs__pr-review__53.json")" "awaiting_owner_approval" "wrong handoff reason"

# 5c: Owner approves exact head while needs-human is still present -> re-entry runs BEFORE skip,
#     removes needs-human, and applies shepherd-ready once quorum passes.
: >"$GH_MUTATIONS"
write_pr_fixture "thelarklanlabs__pr-review__53" "$SHA1" "CLEAN" "larkbot-codex" \
    '["bot-shepherd","bot-review","needs-human"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]'
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__53.json" <<EOF
[
  {"id":1,"user":{"login":"larkbot-claude"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:01:00Z"},
  {"id":2,"user":{"login":"larkbot-gemini"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:02:00Z"},
  {"id":3,"user":{"login":"thelarklan"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:05:00Z"}
]
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_contains "$(<"$GH_MUTATIONS")" "DELETE /repos/thelarklanlabs/pr-review/issues/53/labels/needs-human" "owner approval did not remove needs-human before skip"
assert_contains "$(<"$GH_MUTATIONS")" "labels[]=shepherd-ready" "owner-approved bot PR did not reach shepherd-ready"

# ==============================================================================
# Case 6: controller-* Windows verification lifecycle (windows_needed on clean PR,
#         new head after pass, redundant status POST skip, offline >48h expiry precedence
#         over online probe, and unsafe_controller_automerge escalation).
# ==============================================================================
new_case controller_lifecycle
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":7,"repository":{"nameWithOwner":"thelarklanlabs/controller-bags"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
# 6a: Clean controller-* PR with no windows_verification -> dispatches windows_needed, posts pending status.
write_pr_fixture "thelarklanlabs__controller-bags__7" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]' \
    "thelarklanlabs/controller-bags" "thelarklanlabs/controller-bags"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "clean controller PR should dispatch windows_needed"
assert_contains "$(<"$CURL_LAST_BODY")" '"windows_needed"' "missing windows_needed trigger"
assert_contains "$(<"$GH_MUTATIONS")" "POST /repos/thelarklanlabs/controller-bags/statuses/$SHA1" "missing pending status POST"
assert_not_contains "$(<"$GH_MUTATIONS")" "shepherd-ready" "controller PR must not be ready before Windows pass"

# 6b: Latest shepherd/windows-verify status already pending -> skip redundant status POST.
: >"$GH_MUTATIONS"
write_pr_fixture "thelarklanlabs__controller-bags__7" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"StatusContext","context":"shepherd/windows-verify","state":"PENDING","isRequired":false}]' \
    "thelarklanlabs/controller-bags" "thelarklanlabs/controller-bags"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_not_contains "$(<"$GH_MUTATIONS")" "/statuses/$SHA1" "redundant pending status POST was not skipped"

# 6c: Prior pass on SHA1, new head SHA2 pushed -> dispatches windows_needed again.
cat >"$STATE_DIR/prs/thelarklanlabs__controller-bags__7.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-bags","number":7,"windows_verification":{"head_sha":"$SHA1","status":"pass"}}
EOF
write_pr_fixture "thelarklanlabs__controller-bags__7" "$SHA2" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]' \
    "thelarklanlabs/controller-bags" "thelarklanlabs/controller-bags"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "2" "new head on controller PR should dispatch windows_needed"
assert_contains "$(<"$CURL_LAST_BODY")" '"windows_needed"' "missing windows_needed on new head"

# 6d: Deferred > 48h with probe ONLINE -> windows_deferred_expired wins, NO windows_resume.
cat >"$CFG_FILE" <<'EOF'
PR_SHEPHERD_WEBHOOK_URL="https://t3.example.invalid/webhook"
PR_SHEPHERD_WEBHOOK_SECRET="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
PR_SHEPHERD_HOME_OVEN_PROBE_CMD="true"
EOF
chmod 0600 "$CFG_FILE"
cat >"$STATE_DIR/prs/thelarklanlabs__controller-bags__7.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-bags","number":7,"windows_verification":{"head_sha":"$SHA2","status":"deferred","deferred_since":"2026-01-01T00:00:00Z"}}
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "3" "expired deferral should dispatch"
assert_contains "$(<"$CURL_LAST_BODY")" '"windows_deferred_expired"' "missing windows_deferred_expired"
assert_not_contains "$(<"$CURL_LAST_BODY")" '"windows_resume"' "windows_resume must not fire once expired"

# 6e: Active autoMergeRequest without required shepherd/windows-verify -> hold threads & escalate.
new_case controller_automerge
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":8,"repository":{"nameWithOwner":"thelarklanlabs/controller-quests"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__controller-quests__8" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]' \
    "thelarklanlabs/controller-quests" "thelarklanlabs/controller-quests" '{"enabledAt":"2026-12-20T10:00:00Z"}'
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__controller-quests__8.json" <<EOF
[{"id":1,"user":{"login":"larkbot-codex"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:00:00Z"}]
EOF
cat >"$FIXTURE_DIR/gql_threads_thelarklanlabs__controller-quests__8.json" <<'EOF'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
  {"id":"T_HOLD","isResolved":false,"comments":{"nodes":[{"databaseId":301,"createdAt":"2026-12-20T09:50:00Z","author":{"login":"larkbot-codex"},"authorAssociation":"COLLABORATOR"}],"commentsPageInfo":{"hasNextPage":false,"endCursor":null}}}
],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}
EOF
printf '[]\n' >"$FIXTURE_DIR/rules_thelarklanlabs__controller-quests.json"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_not_contains "$(<"$GH_MUTATIONS")" "RESOLVE T_HOLD" "thread must be held on unsafe controller auto-merge"
assert_contains "$(<"$GH_MUTATIONS")" "labels[]=needs-human" "unsafe controller auto-merge must apply needs-human"
assert_contains "$(<"$CURL_LAST_BODY")" '"pending_handoff"' "unsafe controller auto-merge must queue pending_handoff"

# ==============================================================================
# Case 7: Fingerprint dedupe, same-head bot comment wake, crash retry >35m & cap,
#         and no_progress recheck >15m (without spamming while tick 2 in flight).
# ==============================================================================
new_case dedupe_retries
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":60,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__60" "$SHA1" "BEHIND" "thelarklan" \
    '["bot-shepherd","bot-review"]' '[]'
# Initial dispatch at t=NOW_S
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "initial dispatch failed"
rk1=$(jq -r '.replayKey' "$CURL_LAST_BODY")

# 5 minutes later, tick not done yet (<35m) -> deduped, 0 new calls.
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 300))" run_pf
assert_eq "$(curl_calls)" "1" "unchanged fingerprint <35m must dedupe"

# 36 minutes later, still no last_tick_at -> retry_epoch=1, new replayKey.
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 2160))" run_pf
assert_eq "$(curl_calls)" "2" "uncompleted delivery >35m must retry"
rk2=$(jq -r '.replayKey' "$CURL_LAST_BODY")
[[ "$rk1" != "$rk2" ]] || fail "retry_epoch=1 must produce new replayKey"
assert_eq "$(jq -r '.targets[0].retry_epoch' "$CURL_LAST_BODY")" "1" "expected retry_epoch=1"

# Another 36 minutes later -> retry_epoch=2.
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 4320))" run_pf
assert_eq "$(curl_calls)" "3" "second crash retry should dispatch"
assert_eq "$(jq -r '.targets[0].retry_epoch' "$CURL_LAST_BODY")" "2" "expected retry_epoch=2"

# Another 36 minutes later -> retry limit (2) exhausted -> no dispatch, state=WARN.
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 6480))" run_pf
assert_eq "$(curl_calls)" "3" "must stop retrying past PR_SHEPHERD_MAX_DELIVERY_RETRIES"
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=WARN" "exhausted retries must report state=WARN"

# Now simulate completed no_progress tick (count=1) at t=NOW_S+6500.
tick_iso=$(python3 - "$((NOW_S + 6500))" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
cat >"$STATE_DIR/prs/thelarklanlabs__pr-review__60.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/pr-review","number":60,"last_tick_at":"$tick_iso","last_tick_result":"no_progress","no_progress_count":1}
EOF
# 10 min after tick -> too early (<15m).
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 7100))" run_pf
assert_eq "$(curl_calls)" "3" "no_progress recheck <15m must not dispatch"
# 16 min after tick -> dispatches tick 2!
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 7460))" run_pf
assert_eq "$(curl_calls)" "4" "no_progress recheck >=15m must dispatch tick 2"
# 5 min after tick 2 dispatch (still in flight) -> must NOT re-spam!
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 7760))" run_pf
assert_eq "$(curl_calls)" "4" "in-flight no_progress tick 2 must not re-spam"

# New same-head bot comment changes fingerprint and replayKey -> dispatches immediately.
cat >"$FIXTURE_DIR/gql_threads_thelarklanlabs__pr-review__60.json" <<'EOF'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
  {"id":"T_NEW","isResolved":false,"comments":{"nodes":[{"databaseId":999,"createdAt":"2026-12-20T12:00:00Z","author":{"login":"larkbot-gemini"},"authorAssociation":"COLLABORATOR"}],"commentsPageInfo":{"hasNextPage":false,"endCursor":null}}}
],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}
EOF
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 7800))" run_pf
assert_eq "$(curl_calls)" "5" "new same-head bot comment must change fingerprint and dispatch"

# ==============================================================================
# Case 8: Skip cases (drafts, personal thelarklan/* repo, fork PR, untrusted author,
#         active needs-human, unchanged shepherd-ready, active lock, offline <48h).
# ==============================================================================
new_case skips
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[
  {"number":1,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":true},
  {"number":2,"repository":{"nameWithOwner":"thelarklan/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":3,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"outsider"},"isDraft":false},
  {"number":4,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":5,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":6,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":7,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}
]
EOF
# PR 4: fork PR
write_pr_fixture "thelarklanlabs__pr-review__4" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd"]' '[]' "evilfork/pr-review" "thelarklanlabs/pr-review"
# PR 5: active needs-human
write_pr_fixture "thelarklanlabs__pr-review__5" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd","needs-human"]' '[]'
# PR 6: unchanged shepherd-ready
write_pr_fixture "thelarklanlabs__pr-review__6" "$SHA1" "CLEAN" "thelarklan" '["bot-shepherd","bot-review","shepherd-ready"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true}]'
printf '{"ready_head_sha":"%s","ready_comment_posted":true}\n' "$SHA1" >"$STATE_DIR/preflight/thelarklanlabs__pr-review__6.json"
# PR 7: active lock (<45m)
mkdir -p "$STATE_DIR/locks/thelarklanlabs__pr-review__7.lock.d"
now_iso_str=$(python3 - "$NOW_S" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]) - 60, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
printf '{"tick_id":"t1","started_at":"%s","ttl_seconds":2700}\n' "$now_iso_str" >"$STATE_DIR/locks/thelarklanlabs__pr-review__7.lock.d/meta.json"

PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "all skip cases must result in zero webhook calls"
assert_eq "$(wc -l <"$GH_MUTATIONS" | tr -d '[:space:]')" "0" "all skip cases must make zero GitHub mutations"

# ==============================================================================
# Case 9: Stale lock reclamation (>45m), needs-human removal reset, stale shepherd-ready
#         removal on head change, and closed/merged worktree reaping preserving feedback-log.jsonl.
# ==============================================================================
new_case reap_and_reset
# 9a: Stale lock (>45m) gets reclaimed; fresh lock protects PR 92 from reaping.
mkdir -p "$STATE_DIR/locks/thelarklanlabs__pr-review__90.lock.d"
printf '{"tick_id":"old","started_at":"2020-01-01T00:00:00Z","ttl_seconds":2700}\n' >"$STATE_DIR/locks/thelarklanlabs__pr-review__90.lock.d/meta.json"
mkdir -p "$STATE_DIR/locks/thelarklanlabs__pr-review__92.lock.d"
printf '{"tick_id":"fresh","started_at":"%s","ttl_seconds":2700}\n' "$now_iso_str" >"$STATE_DIR/locks/thelarklanlabs__pr-review__92.lock.d/meta.json"

# 9b: Seed a real git bare cache + worktree for merged PR 91 (unlocked -> reaped) and PR 92 (locked -> preserved).
seed_r="$CASE_DIR/seed_r"
git init -q -b main "$seed_r"
git -C "$seed_r" config user.email "t@example.invalid"
git -C "$seed_r" config user.name "T"
printf 'x\n' >"$seed_r/a.txt"
git -C "$seed_r" add a.txt
git -C "$seed_r" commit -q -m "init"
git clone -q --bare "$seed_r" "$BARE_DIR/pr-review.git"
git -C "$BARE_DIR/pr-review.git" worktree add -q -b pr-91 "$WT_ROOT/pr-review-pr-91" main
git -C "$BARE_DIR/pr-review.git" worktree add -q -b pr-92 "$WT_ROOT/pr-review-pr-92" main

printf '{"repo":"thelarklanlabs/pr-review","number":91,"head_branch":"pr-91"}\n' >"$STATE_DIR/prs/thelarklanlabs__pr-review__91.json"
printf '{"last_fingerprint":"abc"}\n' >"$STATE_DIR/preflight/thelarklanlabs__pr-review__91.json"
printf '{"state":"MERGED","labels":[{"name":"bot-shepherd"}]}\n' >"$FIXTURE_DIR/pr_view_thelarklanlabs__pr-review__91.json"

printf '{"repo":"thelarklanlabs/pr-review","number":92,"head_branch":"pr-92"}\n' >"$STATE_DIR/prs/thelarklanlabs__pr-review__92.json"
printf '{"state":"CLOSED","labels":[]}\n' >"$FIXTURE_DIR/pr_view_thelarklanlabs__pr-review__92.json"
printf '{"record_type":"pushback","entry_id":"keep-me"}\n' >"$STATE_DIR/feedback-log.jsonl"

# 9c: PR 93 had needs-human removed + stale shepherd-ready on old head SHA1 -> reset + remove shepherd-ready.
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":93,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
printf '{"status":"needs_human","round_count":3,"base_merge_count":2,"no_progress_count":2,"handoff_thread_id":"t-old"}\n' >"$STATE_DIR/prs/thelarklanlabs__pr-review__93.json"
printf '{"ready_head_sha":"%s","preflight_handoff_sha":"%s"}\n' "$SHA1" "$SHA1" >"$STATE_DIR/preflight/thelarklanlabs__pr-review__93.json"
write_pr_fixture "thelarklanlabs__pr-review__93" "$SHA2" "BEHIND" "thelarklan" '["bot-shepherd","bot-review","shepherd-ready"]' '[]'

PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
[[ ! -d "$STATE_DIR/locks/thelarklanlabs__pr-review__90.lock.d" ]] || fail "stale lock 90 was not reclaimed"
[[ ! -d "$WT_ROOT/pr-review-pr-91" ]] || fail "merged PR 91 worktree was not reaped"
[[ ! -f "$STATE_DIR/prs/thelarklanlabs__pr-review__91.json" ]] || fail "merged PR 91 state was not removed"
[[ ! -f "$STATE_DIR/preflight/thelarklanlabs__pr-review__91.json" ]] || fail "merged PR 91 preflight state was not removed"
[[ -d "$WT_ROOT/pr-review-pr-92" ]] || fail "locked PR 92 worktree should NOT be reaped"
assert_contains "$(<"$STATE_DIR/feedback-log.jsonl")" "keep-me" "feedback-log.jsonl must be preserved during reap"
assert_eq "$(jq -r '.round_count' "$STATE_DIR/prs/thelarklanlabs__pr-review__93.json")" "0" "needs-human removal did not reset round_count"
assert_eq "$(jq -r '.status' "$STATE_DIR/prs/thelarklanlabs__pr-review__93.json")" "active" "needs-human removal did not reset status"
assert_contains "$(<"$GH_MUTATIONS")" "DELETE /repos/thelarklanlabs/pr-review/issues/93/labels/shepherd-ready" "stale shepherd-ready was not removed"

# ==============================================================================
# Case 10: Daily tick cap (RATE_LIMITED), search ceiling (>=1000 -> FAIL),
#          malformed prs/<key>.json (WARN), and webhook curl failure (nonzero, no status/fp write).
# ==============================================================================
new_case limits_and_errors
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":70,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__70" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd","bot-review"]' '[]'

# 10a: Daily cap reached -> RATE_LIMITED, 0 curl calls.
today_str=$(python3 - "$NOW_S" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]), tz=timezone.utc).strftime("%Y-%m-%d"))
PY
)
printf '{"date":"%s","count":40}\n' "$today_str" >"$STATE_DIR/daily-ticks.json"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "RATE_LIMITED must not call curl"
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=RATE_LIMITED" "expected state=RATE_LIMITED"

# 10b: Search >= 1000 -> fail closed (state=FAIL).
rc=0
GH_SEARCH_CEILING=1 PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected nonzero exit on >=1000 search ceiling"
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=FAIL" "search ceiling must write state=FAIL"

# 10c: Malformed prs/<key>.json -> skipped safely with state=WARN.
printf '{"date":"%s","count":0}\n' "$today_str" >"$STATE_DIR/daily-ticks.json"
printf '{broken-json\n' >"$STATE_DIR/prs/thelarklanlabs__pr-review__70.json"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf 2>/dev/null
assert_eq "$(curl_calls)" "0" "malformed prs state should skip PR"
assert_contains "$(<"$STATE_DIR/preflight.status")" "state=WARN" "malformed prs state should record state=WARN"

# 10d: Webhook curl failure -> nonzero exit, no preflight.status update, no last_fingerprint persisted.
rm -f "$STATE_DIR/prs/thelarklanlabs__pr-review__70.json" "$STATE_DIR/preflight.status"
rc=0
CURL_FAIL=1 PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected nonzero exit on curl failure"
[[ ! -f "$STATE_DIR/preflight.status" ]] || fail "curl failure must not update preflight.status"
[[ ! -f "$STATE_DIR/preflight/thelarklanlabs__pr-review__70.json" ]] || fail "curl failure must not persist last_fingerprint"

# ==============================================================================
# Case 11: Unset probe <48h stays deferred, online probe honors probe_mismatch_until
#          then dispatches windows_resume, and PR_SHEPHERD_MAX_PRS_PER_TICK=3 caps batch size.
# ==============================================================================
new_case resume_and_cap
recent_iso=$(python3 - "$NOW_S" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]) - 3600, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
future_iso=$(python3 - "$NOW_S" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]) + 1800, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":9,"repository":{"nameWithOwner":"thelarklanlabs/controller-yb"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__controller-yb__9" "$SHA1" "CLEAN" "thelarklan" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"StatusContext","context":"shepherd/windows-verify","state":"PENDING","isRequired":false}]' \
    "thelarklanlabs/controller-yb" "thelarklanlabs/controller-yb"
cat >"$STATE_DIR/prs/thelarklanlabs__controller-yb__9.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-yb","number":9,"windows_verification":{"head_sha":"$SHA1","status":"deferred","deferred_since":"$recent_iso"}}
EOF
# 11a: Unset probe within 48h -> stays deferred (0 curl calls).
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf 2>/dev/null
assert_eq "$(curl_calls)" "0" "unset probe within 48h must stay deferred"

# 11b: Initial windows_resume dispatches, then agent writes probe_mismatch_until + last_tick_at;
#      backoff blocks dispatch until expiry, then windows_resume fires AGAIN even with pf.last_fingerprint set!
cat >"$CFG_FILE" <<'EOF'
PR_SHEPHERD_WEBHOOK_URL="https://t3.example.invalid/webhook"
PR_SHEPHERD_WEBHOOK_SECRET="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
PR_SHEPHERD_HOME_OVEN_PROBE_CMD="true"
EOF
chmod 0600 "$CFG_FILE"
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "initial online windows_resume must dispatch"
assert_contains "$(<"$CURL_LAST_BODY")" '"windows_resume"' "missing initial windows_resume trigger"

tick_after_iso=$(python3 - "$NOW_S" <<'PY'
from datetime import datetime, timezone; import sys
print(datetime.fromtimestamp(int(sys.argv[1]) + 10, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
cat >"$STATE_DIR/prs/thelarklanlabs__controller-yb__9.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-yb","number":9,"last_tick_at":"$tick_after_iso","last_tick_result":"deferred","probe_mismatch_until":"$future_iso","windows_verification":{"head_sha":"$SHA1","status":"deferred","deferred_since":"$recent_iso"}}
EOF
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 300))" run_pf
assert_eq "$(curl_calls)" "1" "probe_mismatch_until backoff must block windows_resume"

# 11c: Past probe_mismatch_until with probe online AND pf.last_fingerprint persisted -> dispatches windows_resume again!
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 2000))" run_pf
assert_eq "$(curl_calls)" "2" "online probe past backoff must re-dispatch windows_resume despite persisted last_fingerprint"
assert_contains "$(<"$CURL_LAST_BODY")" '"windows_resume"' "missing post-backoff windows_resume trigger"

# 11d: Batch cap PR_SHEPHERD_MAX_PRS_PER_TICK=3 caps 4 actionable PRs to 3.
new_case max_prs_cap
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[
  {"number":1,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":2,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":3,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":4,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}
]
EOF
for n in 1 2 3 4; do
    write_pr_fixture "thelarklanlabs__pr-review__${n}" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd","bot-review"]' '[]'
done
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "expected 1 batched webhook call"
assert_eq "$(jq '.targets | length' "$CURL_LAST_BODY")" "3" "batch must be capped at PR_SHEPHERD_MAX_PRS_PER_TICK=3"

# ==============================================================================
# Case 12: Round 1 regression tests:
#   12a: Oversized reviews payload (>150 KiB) does not fail with E2BIG Argument list too long
#   12b: Live GraphQL opt-out (bot-shepherd removed after search index) skips with 0 mutations
#   12c: Crash-safe handoff comment retry when comment POST fails after needs-human label write
#   12d: Same-head needs-human removal clears last_fingerprint and re-dispatches immediately
#   12e: Superseded CHANGES_REQUESTED on SHA1 when head is SHA2 does not prematurely wake LLM
#   12f: Probe runs once per tick across multiple deferred controller-* PRs and does not steal stdin or see secret
# ==============================================================================
new_case regressions
# 12a: >150 KiB reviews payload
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":80,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__80" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd","bot-review"]' '[]'
python3 - "$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__80.json" "$SHA1" <<'PY'
import json, sys
from pathlib import Path
body = "X" * 8000
revs = [
    {"id": i, "user": {"login": "larkbot-codex"}, "state": "COMMENTED", "commit_id": sys.argv[2], "submitted_at": f"2026-12-20T10:{i:02d}:00Z", "body": body}
    for i in range(1, 25)
]
raw = json.dumps(revs)
assert len(raw) > 150000
Path(sys.argv[1]).write_text(raw, encoding="utf-8")
PY
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" ">150 KiB reviews payload must not fail with E2BIG"

# 12b: Stale search returns PR whose live GraphQL labels lack bot-shepherd -> 0 mutations, 0 curl.
new_case live_optout
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":81,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__81" "$SHA1" "BEHIND" "thelarklan" '[]' '[]'
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf 2>/dev/null
assert_eq "$(curl_calls)" "0" "live opt-out PR must not dispatch"
assert_eq "$(wc -l <"$GH_MUTATIONS" | tr -d '[:space:]')" "0" "live opt-out PR must not mutate GitHub"

# 12c: Comment POST fails after needs-human label write -> next poll posts comment and dispatches pending_handoff.
new_case handoff_retry
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":82,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"larkbot-codex"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__82" "$SHA1" "BLOCKED" "larkbot-codex" \
    '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true}]'
cat >"$FIXTURE_DIR/events_thelarklanlabs__pr-review__82.json" <<'EOF'
[{"event":"labeled","label":{"name":"bot-shepherd"},"actor":{"login":"thelarklan"}}]
EOF
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__82.json" <<EOF
[
  {"id":1,"user":{"login":"larkbot-claude"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:01:00Z"},
  {"id":2,"user":{"login":"larkbot-gemini"},"state":"APPROVED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:02:00Z"}
]
EOF
rc=0
GH_FAIL_COMMENTS=1 PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected nonzero exit on failed handoff comment POST"
assert_contains "$(<"$GH_MUTATIONS")" "labels[]=needs-human" "label write should have occurred before failure"
assert_eq "$(jq -r '.preflight_handoff_sha' "$STATE_DIR/preflight/thelarklanlabs__pr-review__82.json")" "$SHA1" "handoff sha must be persisted before label write"
assert_eq "$(jq -r '.preflight_handoff_comment_posted' "$STATE_DIR/preflight/thelarklanlabs__pr-review__82.json")" "false" "comment_posted must stay false on failure"

# Next poll: needs-human is now on the PR; preflight must NOT skip, must post missing comment, and must dispatch pending_handoff.
: >"$GH_MUTATIONS"
write_pr_fixture "thelarklanlabs__pr-review__82" "$SHA1" "BLOCKED" "larkbot-codex" \
    '["bot-shepherd","bot-review","needs-human"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true}]'
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 300))" run_pf
assert_contains "$(<"$GH_MUTATIONS")" "POST /repos/thelarklanlabs/pr-review/issues/82/comments" "retry poll must post missing handoff comment"
assert_eq "$(curl_calls)" "1" "retry poll must dispatch pending_handoff"
assert_eq "$(jq -r '.preflight_handoff_comment_posted' "$STATE_DIR/preflight/thelarklanlabs__pr-review__82.json")" "true" "comment_posted should now be true"

# 12d: Same-head needs-human removal with persisted pf.last_fingerprint immediately re-dispatches!
new_case same_head_reentry
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":83,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__83" "$SHA1" "BEHIND" "thelarklan" '["bot-shepherd","bot-review"]' '[]'
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "initial dispatch failed"
# Simulate escalation completed on SHA1 with last_tick_at >= last_dispatched_at, then owner removes needs-human on same SHA1.
cat >"$STATE_DIR/prs/thelarklanlabs__pr-review__83.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/pr-review","number":83,"status":"needs_human","round_count":3,"last_tick_at":"$tick_after_iso","last_tick_result":"escalated","no_progress_count":0}
EOF
PR_SHEPHERD_NOW_EPOCH="$((NOW_S + 300))" run_pf
assert_eq "$(curl_calls)" "2" "same-head needs-human removal must clear last_fingerprint and re-dispatch"

# 12e: Superseded CHANGES_REQUESTED on SHA1 when head is SHA2 must NOT prematurely wake LLM.
new_case superseded_cr
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[{"number":84,"repository":{"nameWithOwner":"thelarklanlabs/pr-review"},"author":{"login":"thelarklan"},"isDraft":false}]
EOF
write_pr_fixture "thelarklanlabs__pr-review__84" "$SHA2" "BLOCKED" "thelarklan" '["bot-shepherd","bot-review"]' \
    '[{"__typename":"CheckRun","name":"verify","status":"COMPLETED","conclusion":"SUCCESS","isRequired":true},{"__typename":"CheckRun","name":"bot-review-quorum","status":"COMPLETED","conclusion":"FAILURE","isRequired":true}]'
cat >"$FIXTURE_DIR/reviews_thelarklanlabs__pr-review__84.json" <<EOF
[{"id":1,"user":{"login":"larkbot-codex"},"state":"CHANGES_REQUESTED","commit_id":"$SHA1","submitted_at":"2026-12-20T10:00:00Z"}]
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "0" "superseded CHANGES_REQUESTED on old SHA1 must not prematurely wake LLM on SHA2"

# 12f: Probe runs once per tick across 2 deferred controller-* PRs, does not steal stdin, and sees no webhook secret.
new_case probe_once_and_stdin
probe_log="$CASE_DIR/probe.log"
probe_script="$CASE_DIR/probe.sh"
cat >"$probe_script" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "\${PR_SHEPHERD_WEBHOOK_SECRET:-}" ]]; then
    exit 99
fi
cat >/dev/null
printf 'hit\n' >>"$probe_log"
EOF
chmod 0755 "$probe_script"
cat >"$CFG_FILE" <<EOF
PR_SHEPHERD_WEBHOOK_URL="https://t3.example.invalid/webhook"
PR_SHEPHERD_WEBHOOK_SECRET="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
PR_SHEPHERD_HOME_OVEN_PROBE_CMD="$probe_script"
EOF
chmod 0600 "$CFG_FILE"
cat >"$FIXTURE_DIR/search.json" <<'EOF'
[
  {"number":10,"repository":{"nameWithOwner":"thelarklanlabs/controller-bags"},"author":{"login":"thelarklan"},"isDraft":false},
  {"number":11,"repository":{"nameWithOwner":"thelarklanlabs/controller-quests"},"author":{"login":"thelarklan"},"isDraft":false}
]
EOF
write_pr_fixture "thelarklanlabs__controller-bags__10" "$SHA1" "CLEAN" "thelarklan" '["bot-shepherd","bot-review"]' \
    '[{"__typename":"StatusContext","context":"shepherd/windows-verify","state":"PENDING","isRequired":false}]' \
    "thelarklanlabs/controller-bags" "thelarklanlabs/controller-bags"
write_pr_fixture "thelarklanlabs__controller-quests__11" "$SHA1" "CLEAN" "thelarklan" '["bot-shepherd","bot-review"]' \
    '[{"__typename":"StatusContext","context":"shepherd/windows-verify","state":"PENDING","isRequired":false}]' \
    "thelarklanlabs/controller-quests" "thelarklanlabs/controller-quests"
cat >"$STATE_DIR/prs/thelarklanlabs__controller-bags__10.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-bags","number":10,"windows_verification":{"head_sha":"$SHA1","status":"deferred","deferred_since":"$recent_iso"}}
EOF
cat >"$STATE_DIR/prs/thelarklanlabs__controller-quests__11.json" <<EOF
{"schema_version":1,"repo":"thelarklanlabs/controller-quests","number":11,"windows_verification":{"head_sha":"$SHA1","status":"deferred","deferred_since":"$recent_iso"}}
EOF
PR_SHEPHERD_NOW_EPOCH="$NOW_S" run_pf
assert_eq "$(curl_calls)" "1" "both deferred controller PRs should dispatch in one batch"
assert_eq "$(jq '.targets | length' "$CURL_LAST_BODY")" "2" "probe must not steal stdin of second PR"
assert_eq "$(wc -l <"$probe_log" | tr -d '[:space:]')" "1" "home-oven probe must execute only once per tick"

printf 'pr_shepherd_preflight_test.sh: all tests passed\n'
