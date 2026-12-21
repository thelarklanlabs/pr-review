#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

mkdir -p "$test_dir/bin"
cat >"$test_dir/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_CALL_LOG"
previous=""
for argument in "$@"; do
    if [[ "$previous" == --input ]]; then
        cp -- "$argument" "$GH_PAYLOAD"
    fi
    previous="$argument"
done
# GitHub Free may reject auto-merge on a private repository (HTTP 422).
if [[ "$FAKE_VISIBILITY" == private && "$*" == *"-X PATCH"* && "$*" == *allow_auto_merge* ]]; then
    printf 'HTTP 422: auto-merge is not available for this repository\n' >&2
    exit 1
fi
case "$*" in
    "api users/thelarklanlabs --jq .type")
        printf '%s\n' "${FAKE_OWNER_TYPE:-Organization}"
        ;;
    "api orgs/thelarklanlabs/installations --jq "*)
        # Apply the real --jq filter of the script to realistic installation data.
        jq_filter=""
        previous=""
        for argument in "$@"; do
            [[ "$previous" == --jq ]] && jq_filter="$argument"
            previous="$argument"
        done
        default_installations='{"installations":[{"app_id":999,"repository_selection":"all","suspended_at":null,"permissions":{"checks":"write","metadata":"read","pull_requests":"write"}}]}'
        printf '%s\n' "${FAKE_INSTALLATIONS:-$default_installations}" | jq -r "$jq_filter"
        ;;
    "api repos/thelarklanlabs/"*" --jq .visibility")
        printf '%s\n' "$FAKE_VISIBILITY"
        ;;
    "api -i repos/thelarklanlabs/"*"/labels/"*)
        all_args="$*"
        path="${all_args#api -i }"
        label_name="${path##*/}"
        if [[ "${FAKE_TIMEOUT_LABEL:-}" == "$label_name" ]]; then
            printf 'Get "https://api.github.com/%s": net/http: TLS handshake timeout\n' "$path" >&2
            exit 1
        fi
        if [[ "${FAKE_ERROR_LABEL:-}" == "$label_name" ]]; then
            printf 'HTTP/2.0 500 Internal Server Error\r\n\r\n{"message":"Server Error"}\n'
            printf 'gh: Server Error (HTTP 500)\n' >&2
            exit 1
        fi
        if [[ -n "${FAKE_EXISTING_LABELS:-}" && ",${FAKE_EXISTING_LABELS}," == *",${label_name},"* ]]; then
            printf 'HTTP/2.0 200 OK\r\n\r\n{"name":"%s"}\n' "$label_name"
        else
            case "${FAKE_LABEL:-missing}" in
                exists) printf 'HTTP/2.0 200 OK\r\n\r\n{"name":"%s"}\n' "$label_name" ;;
                missing)
                    printf 'HTTP/2.0 404 Not Found\r\n\r\n{"message":"Not Found","status":"404"}\n'
                    printf 'gh: Not Found (HTTP 404)\n' >&2
                    exit 1
                    ;;
                error)
                    printf 'HTTP/2.0 500 Internal Server Error\r\n\r\n{"message":"Not Found"}\n'
                    printf 'gh: Server Error (HTTP 500)\n' >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    "api --paginate repos/thelarklanlabs/"*"/rulesets?includes_parents=false --jq "*)
        if [[ -n "${FAKE_EXISTING_ID:-}" ]]; then
            printf '%s\n' "$FAKE_EXISTING_ID"
        fi
        ;;
    "api repos/thelarklanlabs/example/rulesets/55")
        # The live ruleset of pr-review: the old App and the verify CI job.
        printf '%s\n' '{"id":55,"name":"main protection","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[{"type":"deletion"},{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"bot-review-quorum","integration_id":4752010},{"context":"verify","integration_id":15368}]}}]}'
        ;;
    "api repos/thelarklanlabs/example/rulesets/57")
        # A live ruleset with protections that the template does not define.
        printf '%s\n' '{"id":57,"name":"main protection","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[{"type":"deletion"},{"type":"required_signatures"},{"type":"pull_request","parameters":{"required_approving_review_count":2,"require_extra_approval_for_unattributed_changes":true,"allowed_merge_methods":["squash","merge"]}},{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"bot-review-quorum","integration_id":4752010},{"context":"verify","integration_id":15368}]}}]}'
        ;;
    "api repos/thelarklanlabs/example/rulesets/58")
        # A ruleset that also covers release branches.
        printf '%s\n' '{"id":58,"name":"main protection","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH","refs/heads/release/*"],"exclude":[]}},"rules":[{"type":"required_signatures"}]}'
        ;;
    "api repos/thelarklanlabs/example/rulesets/59")
        printf 'HTTP 503: Service Unavailable\n' >&2
        exit 1
        ;;
    "api repos/thelarklanlabs/example/rulesets/56")
        # A check that accepts results from any source has no integration_id.
        printf '%s\n' '{"id":56,"name":"main protection","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"bot-review-quorum","integration_id":4752010},{"context":"any-source"}]}}]}'
        ;;
esac
EOF
chmod +x "$test_dir/bin/gh"

run_enroll() {
    : >"$test_dir/calls"
    rm -f -- "$test_dir/payload.json"
    env PATH="$test_dir/bin:$PATH" \
        GH_CALL_LOG="$test_dir/calls" \
        GH_PAYLOAD="$test_dir/payload.json" \
        "$@"
}

enroll="$project_dir/scripts/enroll-repo.sh"

# Public repository without a ruleset: create it.
run_enroll FAKE_VISIBILITY=public "$enroll" thelarklanlabs/example \
    --app-id 999 --check verify --check custom:7 >"$test_dir/out"
grep -Fq 'api -X PATCH repos/thelarklanlabs/example -F allow_squash_merge=true -F allow_merge_commit=false' "$test_dir/calls" ||
    fail "merge settings were not applied"
for bot in larkbot-codex larkbot-claude larkbot-gemini; do
    grep -Fq "api -X PUT repos/thelarklanlabs/example/collaborators/$bot -f permission=push" "$test_dir/calls" ||
        fail "$bot was not given write access"
done
grep -Fq 'api -X POST repos/thelarklanlabs/example/rulesets --input' "$test_dir/calls" ||
    fail "new ruleset was not created"
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]]' "$test_dir/payload.json")
[[ "$checks" == '[{"context":"bot-review-quorum","integration_id":999},{"context":"verify","integration_id":15368},{"context":"custom","integration_id":7}]' ]] ||
    fail "required checks are wrong: $checks"
[[ "$(jq '[.rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count][0]' "$test_dir/payload.json")" == 2 ]] ||
    fail "ruleset must require 2 approvals"
[[ "$(jq '.bypass_actors | length' "$test_dir/payload.json")" == 0 ]] ||
    fail "ruleset must have no bypass actors"

# The lookup reads every page and leaves out inherited rulesets.
grep -Fq 'api --paginate repos/thelarklanlabs/example/rulesets?includes_parents=false --jq' "$test_dir/calls" ||
    fail "ruleset lookup does not paginate or still includes parent rulesets"

# Existing ruleset: update it in place.
run_enroll FAKE_VISIBILITY=public FAKE_EXISTING_ID=55 "$enroll" thelarklanlabs/example \
    --app-id 999 >"$test_dir/out"
grep -Fq 'api -X PUT repos/thelarklanlabs/example/rulesets/55 --input' "$test_dir/calls" ||
    fail "existing ruleset was not updated"
if grep -Fq 'api -X POST repos/thelarklanlabs/example/rulesets' "$test_dir/calls"; then
    fail "a second ruleset was created"
fi
# A new App ID alone must keep the existing CI check.
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]]' "$test_dir/payload.json")
[[ "$checks" == '[{"context":"bot-review-quorum","integration_id":999},{"context":"verify","integration_id":15368}]' ]] ||
    fail "App change dropped or kept the wrong checks: $checks"

# A --check value with the same name replaces the kept check, and new checks are added once.
run_enroll FAKE_VISIBILITY=public FAKE_EXISTING_ID=55 "$enroll" thelarklanlabs/example \
    --app-id 999 --check verify:42 --check lint --check lint >"$test_dir/out"
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]]' "$test_dir/payload.json")
[[ "$checks" == '[{"context":"bot-review-quorum","integration_id":999},{"context":"verify","integration_id":42},{"context":"lint","integration_id":15368}]' ]] ||
    fail "merged checks are wrong: $checks"

# An unpinned check stays unpinned: no integration_id key, never null.
run_enroll FAKE_VISIBILITY=public FAKE_EXISTING_ID=56 "$enroll" thelarklanlabs/example \
    --app-id 999 >"$test_dir/out"
grep -Fq 'api -X PUT repos/thelarklanlabs/example/rulesets/56 --input' "$test_dir/calls" ||
    fail "ruleset 56 was not updated"
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]]' "$test_dir/payload.json")
[[ "$checks" == '[{"context":"bot-review-quorum","integration_id":999},{"context":"any-source"}]' ]] ||
    fail "unpinned check was changed: $checks"

# --replace-checks drops the existing CI checks.
run_enroll FAKE_VISIBILITY=public FAKE_EXISTING_ID=55 "$enroll" thelarklanlabs/example \
    --app-id 999 --replace-checks >"$test_dir/out"
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context]' "$test_dir/payload.json")
[[ "$checks" == '["bot-review-quorum"]' ]] || fail "--replace-checks kept old checks: $checks"

# An App change keeps protections that the template does not define.
run_enroll FAKE_VISIBILITY=public FAKE_EXISTING_ID=57 "$enroll" thelarklanlabs/example \
    --app-id 999 >"$test_dir/out"
grep -Fq 'api -X PUT repos/thelarklanlabs/example/rulesets/57 --input' "$test_dir/calls" ||
    fail "ruleset 57 was not updated"
rule_types=$(jq -c '[.rules[].type]' "$test_dir/payload.json")
[[ "$rule_types" == '["deletion","required_signatures","pull_request","required_status_checks","non_fast_forward"]' ]] ||
    fail "rules were dropped or reordered: $rule_types"
pull_request=$(jq -c '.rules[] | select(.type == "pull_request") | .parameters' "$test_dir/payload.json")
[[ "$(jq '.require_extra_approval_for_unattributed_changes' <<<"$pull_request")" == true ]] ||
    fail "extra pull_request parameter was dropped: $pull_request"
[[ "$(jq '.required_approving_review_count' <<<"$pull_request")" == 2 ]] ||
    fail "template approval count did not win: $pull_request"
[[ "$(jq -c '.allowed_merge_methods' <<<"$pull_request")" == '["squash"]' ]] ||
    fail "template merge methods did not win: $pull_request"
checks=$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context]' "$test_dir/payload.json")
[[ "$checks" == '["bot-review-quorum","verify"]' ]] || fail "checks are wrong after App change: $checks"
[[ "$(jq '.bypass_actors | length' "$test_dir/payload.json")" == 0 ]] ||
    fail "ruleset must have no bypass actors"

# Private repository on GitHub Free: no auto-merge field, bots still get access, no ruleset.
run_enroll FAKE_VISIBILITY=private "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out" ||
    fail "private enrollment failed"
grep -Fq 'api -X PATCH repos/thelarklanlabs/example -F allow_squash_merge=true' "$test_dir/calls" ||
    fail "private repository did not get merge settings"
if grep -Fq 'allow_auto_merge' "$test_dir/calls"; then
    fail "private repository got the auto-merge setting"
fi
for bot in larkbot-codex larkbot-claude larkbot-gemini; do
    grep -Fq "api -X PUT repos/thelarklanlabs/example/collaborators/$bot -f permission=push" "$test_dir/calls" ||
        fail "private repository did not give $bot write access"
done
if grep -Fq '/rulesets' "$test_dir/calls"; then
    fail "private repository got a ruleset call"
fi
grep -Fq 'advisory' "$test_dir/out" || fail "private repository result was not explained"
if grep -Fq 'auto-merge allowed' "$test_dir/out"; then
    fail "private repository summary claims auto-merge"
fi

# Public repository: auto-merge is allowed.
run_enroll FAKE_VISIBILITY=public "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out"
grep -Fq -- '-F allow_auto_merge=true' "$test_dir/calls" || fail "public repository did not allow auto-merge"

# Dry run: read only.
run_enroll FAKE_VISIBILITY=public "$enroll" thelarklanlabs/example --app-id 999 --dry-run >"$test_dir/out"
if grep -Eq -- '-X (PATCH|PUT|POST)' "$test_dir/calls"; then
    fail "dry run changed GitHub"
fi
grep -Fq 'would run: gh api -X POST repos/thelarklanlabs/example/rulesets' "$test_dir/out" ||
    fail "dry run did not show the planned ruleset call"
for expected_label in bot-review bot-shepherd shepherd-ready needs-human; do
    grep -Fq "would run: gh api -X POST repos/thelarklanlabs/example/labels -f name=$expected_label" "$test_dir/out" ||
        fail "dry run did not show planned creation of label $expected_label"
done

# The App must be installed for the owner before the ruleset requires its check.
assert_refused_without_writes() {
    local message="$1"
    shift
    if run_enroll FAKE_VISIBILITY=public "$@" >"$test_dir/out" 2>"$test_dir/err"; then
        fail "$message"
    fi
    if grep -Eq -- '-X (PATCH|PUT|POST)' "$test_dir/calls"; then
        fail "$message: GitHub was changed before the refusal"
    fi
}
assert_refused_without_writes "App not installed on the owner was accepted" \
    "$enroll" thelarklanlabs/example --app-id 4752010
grep -Fq 'App 4752010 is not installed on thelarklanlabs' "$test_dir/err" || fail "missing installation was not explained"
installation_json() {
    local selection="$1" suspended_at="$2" checks="$3" pulls="${4:-write}"
    jq -cn --arg selection "$selection" --argjson suspended_at "$suspended_at" --arg checks "$checks" \
        --arg pulls "$pulls" \
        '{installations: [{app_id: 999, repository_selection: $selection, suspended_at: $suspended_at,
          permissions: ({checks: $checks, metadata: "read"}
            + (if $pulls == "none" then {} else {pull_requests: $pulls} end))}]}'
}
assert_refused_without_writes "App installation without pull_requests access was accepted" \
    FAKE_INSTALLATIONS="$(installation_json all null write none)" "$enroll" thelarklanlabs/example --app-id 999
grep -Fq "has pull_requests permission 'none'" "$test_dir/err" || fail "pull_requests permission was not explained"
run_enroll FAKE_VISIBILITY=public FAKE_INSTALLATIONS="$(installation_json all null write read)" \
    "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out" ||
    fail "pull_requests read was not accepted"
assert_refused_without_writes "App with selected repositories was accepted without confirmation" \
    FAKE_INSTALLATIONS="$(installation_json selected null write)" "$enroll" thelarklanlabs/example --app-id 999
assert_refused_without_writes "suspended App installation was accepted" \
    FAKE_INSTALLATIONS="$(installation_json all '"2026-11-22T10:00:00Z"' write)" "$enroll" thelarklanlabs/example --app-id 999
grep -Fq 'is suspended on thelarklanlabs' "$test_dir/err" || fail "suspension was not explained"
assert_refused_without_writes "App installation without checks write was accepted" \
    FAKE_INSTALLATIONS="$(installation_json all null read)" "$enroll" thelarklanlabs/example --app-id 999
grep -Fq "has checks permission 'read'" "$test_dir/err" || fail "checks permission was not explained"
assert_refused_without_writes "user-owned repository was accepted without confirmation" \
    FAKE_OWNER_TYPE=User "$enroll" thelarklanlabs/example --app-id 999
grep -Fq -- '--skip-install-check' "$test_dir/err" || fail "user-owned refusal did not name the override"
run_enroll FAKE_VISIBILITY=public FAKE_OWNER_TYPE=User "$enroll" thelarklanlabs/example \
    --app-id 999 --skip-install-check >"$test_dir/out" || fail "--skip-install-check did not proceed"
if grep -Fq 'api users/' "$test_dir/calls"; then
    fail "--skip-install-check still checked the installation"
fi

# The script does not change branch coverage, and it reads everything before any write.
assert_refused_without_writes "ruleset with release branches was narrowed" \
    FAKE_EXISTING_ID=58 "$enroll" thelarklanlabs/example --app-id 999
grep -Fq 'does not change branch coverage' "$test_dir/err" || fail "branch coverage refusal was not explained"
assert_refused_without_writes "failed ruleset read still changed settings" \
    FAKE_EXISTING_ID=59 "$enroll" thelarklanlabs/example --app-id 999

# Managed labels (bot-review and PR Shepherd) are created once and reused after that.
run_enroll FAKE_VISIBILITY=private FAKE_LABEL=missing "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out" ||
    fail "enrollment failed when managed labels were missing"
grep -Fq 'api -X POST repos/thelarklanlabs/example/labels -f name=bot-review -f color=0e8a16 -f description=Ask the review bots to review this pull request --silent' "$test_dir/calls" ||
    fail "missing bot-review label was not created with expected metadata"
grep -Fq 'api -X POST repos/thelarklanlabs/example/labels -f name=bot-shepherd -f color=1d76db -f description=Opt this PR into automated PR Shepherd handling --silent' "$test_dir/calls" ||
    fail "missing bot-shepherd label was not created with expected metadata"
grep -Fq 'api -X POST repos/thelarklanlabs/example/labels -f name=shepherd-ready -f color=0e8a16 -f description=All required checks and bot reviews passed under PR Shepherd --silent' "$test_dir/calls" ||
    fail "missing shepherd-ready label was not created with expected metadata"
grep -Fq 'api -X POST repos/thelarklanlabs/example/labels -f name=needs-human -f color=d93f0b -f description=PR Shepherd escalated this PR for human review --silent' "$test_dir/calls" ||
    fail "missing needs-human label was not created with expected metadata"
grep -Fq 'labels: bot-review, bot-shepherd, shepherd-ready, needs-human' "$test_dir/out" ||
    fail "label summary was missing from enrollment output"

run_enroll FAKE_VISIBILITY=private FAKE_LABEL=exists "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out" ||
    fail "enrollment failed when managed labels existed"
if grep -Fq 'repos/thelarklanlabs/example/labels -f' "$test_dir/calls"; then
    fail "existing managed labels were created again"
fi

# Partial backfill: only missing labels are created.
run_enroll FAKE_VISIBILITY=private FAKE_LABEL=missing FAKE_EXISTING_LABELS=bot-review "$enroll" thelarklanlabs/example --app-id 999 >"$test_dir/out" ||
    fail "enrollment failed when backfilling shepherd labels"
if grep -Fq 'name=bot-review' "$test_dir/calls"; then
    fail "existing bot-review label was created again during partial backfill"
fi
for expected_label in bot-shepherd shepherd-ready needs-human; do
    grep -Fq "api -X POST repos/thelarklanlabs/example/labels -f name=$expected_label " "$test_dir/calls" ||
        fail "missing label $expected_label was not created during partial backfill"
done

assert_refused_without_writes "label read error was ignored" \
    FAKE_LABEL=error "$enroll" thelarklanlabs/example --app-id 999
assert_refused_without_writes "shepherd label read error was ignored" \
    FAKE_LABEL=missing FAKE_ERROR_LABEL=bot-shepherd "$enroll" thelarklanlabs/example --app-id 999
assert_refused_without_writes "timeout on repo containing 404 was treated as missing label" \
    FAKE_LABEL=missing FAKE_TIMEOUT_LABEL=bot-shepherd "$enroll" thelarklanlabs/project-404 --app-id 999
grep -Fq 'cannot read label bot-shepherd on thelarklanlabs/project-404' "$test_dir/err" ||
    fail "timeout error on project-404 was not reported"
grep -Fq 'TLS handshake timeout' "$test_dir/err" ||
    fail "timeout reason was missing from project-404 error"

# Invalid input.
if run_enroll FAKE_VISIBILITY=public "$enroll" thelarklanlabs/example --app-id abc >/dev/null 2>&1; then
    fail "non-numeric App ID was accepted"
fi
if run_enroll FAKE_VISIBILITY=public "$enroll" 'bad repo' --app-id 1 >/dev/null 2>&1; then
    fail "invalid repository name was accepted"
fi

printf 'enroll-repo tests passed\n'
