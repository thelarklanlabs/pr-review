#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
unset PR_REVIEW_NETWORK_TIMEOUT PR_WATCH_NETWORK_TIMEOUT PR_WATCH_TRUSTED_AUTHORS PR_WATCH_WAIVER_OWNER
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

apply_filter() {
    while (($# > 1)); do
        if [[ "$1" == "--jq" ]]; then
            jq -r "$2"
            return
        fi
        shift
    done
    printf 'missing --jq filter\n' >&2
    return 10
}

if [[ "$*" == "auth status" ]]; then
    exit 0
fi
if [[ "$1" == "api" && "${2:-}" == "user" ]]; then
    printf '%s\n' "${GH_LOGIN:-larkbot-codex}"
    exit 0
fi
if [[ "$1" == "search" && "${2:-}" == "prs" ]]; then
    if [[ "$GH_SCENARIO" == "fail-search" ]]; then
        printf 'simulated search failure\n' >&2
        exit 9
    fi
    if [[ "$GH_SCENARIO" == "ceiling" ]]; then
        for number in $(seq 1 1000); do
            printf 'thelarklan/repo\t%s\tother-user\tfalse\n' "$number"
        done
        exit 0
    fi
    if [[ "$GH_SCENARIO" == "self-draft" ]]; then
        printf 'thelarklan/self\t1\tlarkbot-codex\tfalse\n'
        printf 'thelarklan/draft\t2\tother-user\ttrue\n'
        exit 0
    fi
    if [[ "$GH_SCENARIO" == "trusted-authors" ]]; then
        printf 'thelarklan/repo\t1\toutsider\tfalse\n'
        printf 'thelarklan/repo\t2\tTHELARKLAN\tfalse\n'
        printf 'thelarklan/repo\t3\tthelarklan\tfalse\n'
        exit 0
    fi
    printf 'thelarklan/repo\t1\tother-user\tfalse\n'
    if [[ "$GH_SCENARIO" == mixed-* ]]; then
        printf 'thelarklan/repo\t2\tother-user\tfalse\n'
    fi
    exit 0
fi

endpoint=" $* "
case "${GH_FAIL_STAGE:-}" in
    details) failure_pattern=" /repos/thelarklan/repo/pulls/1 " ;;
    reviews) failure_pattern=" /repos/thelarklan/repo/pulls/1/reviews?" ;;
    timeline) failure_pattern=" /repos/thelarklan/repo/issues/1/timeline?" ;;
    threads) failure_pattern=" api graphql " ;;
    thread-comments) failure_pattern=" threadId=THREAD_1 " ;;
    commands) failure_pattern=" /repos/thelarklan/repo/issues/1/comments?" ;;
    waivers) failure_pattern=" /repos/thelarklan/repo/issues/1/comments?per_page=100 " ;;
    "") failure_pattern="" ;;
    *) exit 10 ;;
esac
if [[ -n "$failure_pattern" && "$endpoint" == *"$failure_pattern"* ]]; then
    printf 'simulated API failure\n' >&2
    exit 9
fi

case "$endpoint" in
    *" /repos/thelarklan/repo/pulls/1 "*)
        printf '%s\tfalse\tother-user\n' "${GH_PR1_HEAD:-head-one}"
        ;;
    *" /repos/thelarklan/repo/pulls/2 "*)
        if [[ "$GH_SCENARIO" == "trusted-authors" ]]; then
            printf 'head-two\tfalse\tTheLarkLan\n'
        else
            printf 'head-two\tfalse\tother-user\n'
        fi
        ;;
    *" /repos/thelarklan/repo/pulls/3 "*)
        printf 'head-three\tfalse\toutsider\n'
        ;;
    *" /repos/thelarklan/repo/pulls/2/reviews?per_page=100 "* | \
    *" /repos/thelarklan/repo/pulls/3/reviews?per_page=100 "*) ;;
    *" /repos/thelarklan/repo/pulls/1/reviews?per_page=100 "*)
        case "$GH_SCENARIO" in
            new-head | mixed-waiver-failure) ;;
            dismissed)
                printf 'larkbot-codex\t%s\t2026-08-26T10:00:00Z\tDISMISSED\t10\n' "${GH_PR1_HEAD:-head-one}"
                ;;
            active-cr-old)
                printf 'larkbot-codex\toldhead0123456789abcdef0123456789abcdef0\t2026-08-26T10:00:00Z\tCHANGES_REQUESTED\t10\n'
                ;;
            commented-only-head)
                printf 'larkbot-codex\thead-one\t2026-08-26T10:00:00Z\tCOMMENTED\t10\n'
                ;;
            approved-then-commented-head | approved-then-commented-head-old-cmd | approved-then-commented-head-new-cmd)
                printf 'larkbot-codex\thead-one\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'larkbot-codex\thead-one\t2026-08-26T10:05:00Z\tCOMMENTED\t11\n'
                ;;
            tiered-defer)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-push-dismissed | mixed-push-dismissed-failure)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tDISMISSED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-manual-dismissed)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tDISMISSED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-first-pass)
                printf 'larkbot-claude\thead-one\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-self-dissent)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tCHANGES_REQUESTED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-settled)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                printf 'larkbot-claude\thead-one\t2026-08-26T10:05:00Z\tAPPROVED\t12\n'
                ;;
            tiered-peer-commented-head)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                printf 'larkbot-claude\thead-one\t2026-08-26T10:05:00Z\tCOMMENTED\t12\n'
                ;;
            tiered-human-dissent)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'thelarklan\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            tiered-override | tiered-override-untrusted | mixed-override-failure)
                printf 'larkbot-codex\thead-old\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                printf 'larkbot-claude\thead-old\t2026-08-26T10:01:00Z\tCHANGES_REQUESTED\t11\n'
                ;;
            *)
                printf 'larkbot-codex\thead-one\t2026-08-26T10:00:00Z\tAPPROVED\t10\n'
                ;;
        esac
        ;;
    *" /repos/thelarklan/repo/issues/1/timeline?per_page=100 "*)
        if [[ "$GH_SCENARIO" == "ready" ]]; then
            printf '20\t2026-08-26T10:01:00Z\n'
        elif [[ "$GH_SCENARIO" == "tiered-push-dismissed" ]]; then
            printf 'approved\thead-one\n'
        elif [[ "$GH_SCENARIO" == "tiered-manual-dismissed" ]]; then
            printf 'approved\t\n'
        fi
        ;;
    *" api graphql "*)
        if [[ "$endpoint" == *" threadId=THREAD_1 "* ]]; then
            case "$endpoint" in
                *" cursor=CURSOR_1 "*)
                    printf '%s\n' '{"data":{"node":{"comments":{"nodes":[
                        {"databaseId":130,"createdAt":"2026-08-26T10:04:00Z","author":{"login":"contributor"},"authorAssociation":"MEMBER"}
                    ],"pageInfo":{"hasNextPage":true,"endCursor":"CURSOR_2"}}}}}'
                    ;;
                *" cursor=CURSOR_2 "*)
                    printf '%s\n' '{"data":{"node":{"comments":{"nodes":[
                        {"databaseId":131,"createdAt":"2026-08-26T10:05:00Z","author":{"login":"contributor"},"authorAssociation":"MEMBER"},
                        {"databaseId":132,"createdAt":"2026-08-26T10:06:00Z","author":{"login":"outsider"},"authorAssociation":"NONE"}
                    ],"pageInfo":{"hasNextPage":false,"endCursor":"CURSOR_3"}}}}}'
                    ;;
                *) exit 10 ;;
            esac | apply_filter "$@"
            exit
        fi
        page_info_key=pageInfo
        if [[ "$endpoint" == *"commentsPageInfo: pageInfo"* ]]; then
            page_info_key=commentsPageInfo
        fi
        jq -n --arg scenario "$GH_SCENARIO" --arg failure "${GH_FAIL_STAGE:-}" --arg page_info_key "$page_info_key" '
            def comment($id; $time; $login; $association):
                {databaseId: $id, createdAt: $time, author: {login: $login}, authorAssociation: $association};
            def thread($id; $resolved; $root; $reply; $long):
                {id: $id, isResolved: $resolved, comments: {
                    nodes: ([comment(1; "2026-08-26T09:59:00Z"; $root; "MEMBER"), $reply] +
                            (if $long then [range(32; 130) | comment(.; "2026-08-26T10:02:00Z"; "other-user"; "NONE")] else [] end)),
                    ($page_info_key): {hasNextPage: $long, endCursor: "CURSOR_1"}
                }};
            (if $scenario == "thread" then
                [thread("THREAD_1"; false; "larkbot-codex"; comment(30; "2026-08-26T10:02:00Z"; "other-user"; "COLLABORATOR"); false)]
            elif $scenario == "thread-untrusted" then
                [thread("THREAD_1"; false; "larkbot-codex"; comment(33; "2026-08-26T10:02:00Z"; "outsider"; "NONE"); false)]
            elif $scenario == "resolved-thread" or $scenario == "other-thread" then
                [thread("THREAD_1"; ($scenario == "resolved-thread");
                    (if $scenario == "other-thread" then "larkbot-claude" else "larkbot-codex" end);
                    comment(31; "2026-08-26T10:02:00Z"; "other-user"; "COLLABORATOR"); true)]
            elif $scenario == "truncated-thread" or $scenario == "mixed-failure" then
                [thread("THREAD_1"; false; "larkbot-codex"; comment(31; "2026-08-26T10:02:00Z"; "other-user"; "COLLABORATOR");
                    ($scenario == "truncated-thread" or $failure == "thread-comments"))]
            else [] end) as $threads |
            {data: {repository: {pullRequest: {reviewThreads: {nodes: $threads, pageInfo: {hasNextPage: false}}}}}}
        ' | apply_filter "$@"
        ;;
    *" /repos/thelarklan/repo/issues/1/comments?per_page=100 "*)
        if [[ -n "${GH_WAIVER_COMMENTS_JSON:-}" ]]; then
            printf '%s\n' "$GH_WAIVER_COMMENTS_JSON"
        else
            printf '[]\n'
        fi | apply_filter "$@"
        ;;
    *" /repos/thelarklan/repo/issues/2/comments?per_page=100 "* | \
    *" /repos/thelarklan/repo/issues/3/comments?per_page=100 "*)
        printf '[]\n' | apply_filter "$@"
        ;;
    *" /repos/thelarklan/repo/issues/1/comments?per_page=100&since=2026-08-26T10:05:00Z "*)
        if [[ "$GH_SCENARIO" == "approved-then-commented-head-old-cmd" ]]; then
            jq -cn '[{id: 41, created_at: "2026-08-26T10:03:00Z", user: {login: "other-user"}, author_association: "COLLABORATOR", body: "@larkbot-codex review"}]'
        elif [[ "$GH_SCENARIO" == "approved-then-commented-head-new-cmd" ]]; then
            jq -cn '[{id: 42, created_at: "2026-08-26T10:06:00Z", user: {login: "other-user"}, author_association: "COLLABORATOR", body: "@larkbot-codex review"}]'
        else
            printf '[]\n'
        fi | apply_filter "$@"
        ;;
    *" /repos/thelarklan/repo/issues/1/comments?per_page=100&since=2026-08-26T10:00:00Z "*)
        # Apply the real --jq filter of pr-watch to a JSON fixture, so the tests cover the filter.
        association=""
        case "$GH_SCENARIO" in
            command | tiered-override) association=COLLABORATOR ;;
            command-untrusted | tiered-override-untrusted) association=NONE ;;
        esac
        if [[ -n "$association" ]]; then
            jq -cn \
                --arg id "${GH_EVENT_ID:-40}" \
                --arg created_at "${GH_EVENT_TIME:-2026-08-26T10:03:00Z}" \
                --arg association "$association" \
                --arg body "${GH_COMMENT_BODY:-@larkbot-codex please review again}" \
                '[{id: ($id | tonumber), created_at: $created_at, user: {login: "other-user"}, author_association: $association, body: $body}]'
        else
            printf '[]\n'
        fi | apply_filter "$@"
        ;;
    *)
        printf 'unexpected gh call: %s\n' "$*" >&2
        exit 10
        ;;
esac
EOF
chmod +x "$test_dir/bin/gh"

cat >"$test_dir/bin/timeout" <<'EOF'
#!/bin/bash
if [[ -n "${WATCH_TIMEOUT_CAPTURE:-}" ]]; then
    printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" >>"$WATCH_TIMEOUT_CAPTURE"
fi
exec /usr/bin/timeout "$@"
EOF
chmod +x "$test_dir/bin/timeout"

run_watch() {
    local scenario="$1" state_file="$2"
    shift 2
    : >"$test_dir/stdout"
    : >"$test_dir/stderr"
    : >"$test_dir/gh-calls"
    set +e
    env PATH="$test_dir/bin:$PATH" \
        GH_CALL_LOG="$test_dir/gh-calls" \
        GH_SCENARIO="$scenario" \
        GH_EVENT_ID="${GH_EVENT_ID:-}" \
        GH_EVENT_TIME="${GH_EVENT_TIME:-}" \
        PR_WATCH_STATE="$state_file" \
        "$@" "$project_dir/bin/pr-watch" \
        >"$test_dir/stdout" 2>"$test_dir/stderr"
    watch_status=$?
    set -e
}

run_watch new-head "$test_dir/new-head.state"
[[ "$watch_status" -eq 0 ]] || fail "new-head watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "new head was not reported"
grep -Fq 'search prs --owner thelarklan --state open' "$test_dir/gh-calls" || \
    fail "default owner was not searched"

run_watch new-head "$test_dir/two-owners.state" PR_WATCH_OWNER=thelarklan,thelarklanlabs
[[ "$watch_status" -eq 0 ]] || fail "two-owner watch failed"
grep -Fq 'search prs --owner thelarklan --owner thelarklanlabs --state open' "$test_dir/gh-calls" || \
    fail "both owners were not searched in one call"

run_watch new-head "$test_dir/bad-owner.state" 'PR_WATCH_OWNER=thelarklan;other'
[[ "$watch_status" -eq 2 ]] || fail "invalid owner list was accepted"

# Opt-in: with a label, the search returns only pull requests that carry it.
if grep -Fq -- '--label' "$test_dir/gh-calls"; then
    fail "search without PR_WATCH_LABEL used a label filter"
fi
run_watch new-head "$test_dir/label.state" PR_WATCH_LABEL=bot-review
[[ "$watch_status" -eq 0 ]] || fail "labeled watch failed"
grep -Fq 'search prs --owner thelarklan --label bot-review --state open' "$test_dir/gh-calls" ||
    fail "opt-in label was not passed to the search"
run_watch new-head "$test_dir/bad-label.state" 'PR_WATCH_LABEL=bot review'
[[ "$watch_status" -eq 2 ]] || fail "invalid label was accepted"

touch "$test_dir/persistent-lock.state.lock"
run_watch new-head "$test_dir/persistent-lock.state"
[[ "$watch_status" -eq 0 ]] || fail "an unlocked lock file wedged the watcher"

held_state="$test_dir/held-lock.state"
exec {held_lock_fd}>"${held_state}.lock"
flock -n "$held_lock_fd" || fail "could not hold the watcher test lock"
run_watch new-head "$held_state"
[[ "$watch_status" -ne 0 ]] || fail "a concurrent watcher was accepted"
grep -Fq 'another watcher is using' "$test_dir/stderr" || \
    fail "concurrent watcher failure was not explained"
exec {held_lock_fd}>&-

# pr-watch is a standalone script, so it needs bash and core tools on PATH.
# Link those tools into a separate directory and leave out flock.
no_flock_bin="$test_dir/no-flock-bin"
mkdir -p "$no_flock_bin"
for tool in bash env cat cut date dirname grep jq mkdir mktemp mv rm sed sort timeout touch tr; do
    if tool_path=$(type -P "$tool"); then
        ln -sf "$tool_path" "$no_flock_bin/$tool"
    fi
done
run_watch quiet "$test_dir/missing-flock.state" PATH="$test_dir/bin:$no_flock_bin"
[[ "$watch_status" -ne 0 ]] || fail "watcher without flock succeeded"
grep -Fq 'flock is not installed' "$test_dir/stderr" || \
    fail "missing flock was reported as a lock collision"

run_watch dismissed "$test_dir/dismissed.state"
[[ "$watch_status" -eq 0 ]] || fail "dismissed-review watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "dismissed review suppressed work"

# A COMMENTED-only review on HEAD is not a decisive review and must keep the PR queued.
run_watch commented-only-head "$test_dir/commented-only.state"
[[ "$watch_status" -eq 0 ]] || fail "commented-only-head watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "COMMENTED-only review on HEAD suppressed work"

# APPROVED on HEAD followed by COMMENTED on HEAD stays reviewed and advances since= to the COMMENTED reply.
run_watch approved-then-commented-head "$test_dir/approved-commented.state"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] ||
    fail "APPROVED then COMMENTED on HEAD was unexpectedly re-queued"
run_watch approved-then-commented-head-old-cmd "$test_dir/approved-commented-old.state"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] ||
    fail "command older than COMMENTED follow-up re-queued reviewed HEAD"
run_watch approved-then-commented-head-new-cmd "$test_dir/approved-commented-new.state"
[[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "command newer than COMMENTED follow-up did not wake reviewed HEAD"

run_watch self-draft "$test_dir/self-draft.state"
[[ "$watch_status" -eq 0 ]] || fail "self/draft watch failed"
[[ ! -s "$test_dir/stdout" ]] || fail "self-authored or draft PR was reported"
if grep -q '/pulls/' "$test_dir/gh-calls"; then
    fail "self-authored or draft PR triggered detail calls"
fi

run_watch quiet "$test_dir/quiet.state" PR_WATCH_VERBOSE=1
[[ "$watch_status" -eq 0 ]] || fail "quiet watch failed"
[[ ! -s "$test_dir/stdout" ]] || fail "quiet watch printed actionable work"
grep -Fq 'pr-watch: checked 1 open PR(s)' "$test_dir/stderr" || fail "verbose count is missing"
grep -Fq 'api --paginate /repos/thelarklan/repo/pulls/1/reviews?per_page=100' "$test_dir/gh-calls" ||
    fail "reviews were not fully paginated"

ready_state="$test_dir/ready.state"
run_watch ready "$ready_state"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "ready event was not reported"
run_watch ready "$ready_state"
[[ ! -s "$test_dir/stdout" ]] || fail "ready event was reported twice"

thread_state="$test_dir/thread.state"
run_watch thread "$thread_state"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "unresolved direct reply was not reported"
run_watch thread "$thread_state"
[[ ! -s "$test_dir/stdout" ]] || fail "direct reply was reported twice"

for scenario in resolved-thread other-thread; do
    run_watch "$scenario" "$test_dir/$scenario.state"
    [[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "$scenario triggered a follow-up"
    if grep -Fq 'threadId=THREAD_1' "$test_dir/gh-calls"; then
        fail "$scenario caused a request for another page of comments"
    fi
done

run_watch thread-untrusted "$test_dir/thread-untrusted.state"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "thread reply from an outside commenter was reported"

truncated_state="$test_dir/truncated.state"
run_watch truncated-thread "$truncated_state"
[[ "$watch_status" -eq 0 && "$(<"$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "the watcher did not report a reply in a thread with over 100 comments"
grep -Fqx 'thelarklan/repo#1 conversation head-one thread 131' "$truncated_state" ||
    fail "the watcher did not select the newest trusted reply across all pages"

command_state="$test_dir/command.state"
run_watch command "$command_state"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "explicit review command was not reported"
run_watch command "$command_state"
[[ ! -s "$test_dir/stdout" ]] || fail "explicit review command was reported twice"

for command_body in '@larkbot-codex review' '@larkbot-codex please review again' \
    '/review larkbot-codex' $'Request:\n \t/ReView\tLarkbot-Codex!'; do
    GH_COMMENT_BODY="$command_body" run_watch command "$test_dir/explicit.state"
    [[ "$watch_status" -eq 0 && "$(<"$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
        fail "line-start command did not request a follow-up: $command_body"
    : >"$test_dir/explicit.state"
done

run_watch command-untrusted "$test_dir/command-untrusted.state"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "review command from an outside commenter was reported"

run_watch command-untrusted "$test_dir/command-custom-trust.state" PR_WATCH_TRUSTED_ASSOCIATIONS=OWNER,NONE
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "PR_WATCH_TRUSTED_ASSOCIATIONS was not applied"

run_watch command "$test_dir/bad-trust.state" 'PR_WATCH_TRUSTED_ASSOCIATIONS=OWNER;NONE'
[[ "$watch_status" -eq 2 ]] || fail "invalid trusted association list was accepted"

cap_state="$test_dir/cap.state"
GH_EVENT_ID=50 GH_EVENT_TIME=2026-08-26T10:03:00Z run_watch command "$cap_state"
GH_EVENT_ID=51 GH_EVENT_TIME=2026-08-26T10:04:00Z run_watch command "$cap_state"
GH_EVENT_ID=52 GH_EVENT_TIME=2026-08-26T10:05:00Z run_watch command "$cap_state"
[[ "$watch_status" -eq 0 ]] || fail "follow-up escalation failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "escalation did not surface the PR"
grep -Fq 'pr-watch: ESCALATE:' "$test_dir/stderr" || fail "follow-up cap did not request escalation"
GH_EVENT_ID=52 GH_EVENT_TIME=2026-08-26T10:05:00Z run_watch command "$cap_state"
[[ ! -s "$test_dir/stdout" ]] || fail "escalation event was reported twice"

run_watch quiet "$test_dir/mismatch.state" PR_WATCH_REVIEWER=larkbot-gemini
[[ "$watch_status" -ne 0 ]] || fail "identity mismatch was accepted"
grep -Fq 'authenticated as larkbot-codex, expected larkbot-gemini' "$test_dir/stderr" ||
    fail "identity mismatch was not explained"

run_watch fail-search "$test_dir/failure.state"
[[ "$watch_status" -ne 0 ]] || fail "API failure returned success"
[[ ! -s "$test_dir/stdout" ]] || fail "API failure printed actionable work"
grep -Fq 'GitHub pull-request search failed' "$test_dir/stderr" || fail "API failure was silent"

assert_isolated_failure() {
    local stage="$1"
    [[ "$watch_status" -eq 0 && "$(<"$test_dir/stdout")" == "thelarklan/repo#2" ]] ||
        fail "$stage failure on PR #1 prevented PR #2 from being reported"
    grep -Eq '^pr-watch: WARN: .+; skipping thelarklan/repo#1$' "$test_dir/stderr" ||
        fail "$stage failure on PR #1 did not log a warning"
}

for stage in details reviews timeline threads thread-comments commands; do
    GH_FAIL_STAGE="$stage" run_watch mixed-failure "$test_dir/mixed-$stage.state"
    assert_isolated_failure "$stage"
done
[[ ! -s "$test_dir/mixed-commands.state" ]] || fail "the watcher recorded a partially checked PR"

GH_FAIL_STAGE=details run_watch quiet "$test_dir/all-failed.state"
[[ "$watch_status" -eq 1 && ! -s "$test_dir/stdout" ]] || fail "total PR API failure returned success"
grep -Fq 'pr-watch: WARN:' "$test_dir/stderr" || fail "total PR API failure did not log a warning"

run_watch trusted-authors "$test_dir/trusted-authors.state" PR_WATCH_TRUSTED_AUTHORS=thelarklan,larkbot-claude
[[ "$watch_status" -eq 0 && "$(<"$test_dir/stdout")" == "thelarklan/repo#2" ]] ||
    fail "the author filter did not retain only the trusted PR"
if grep -Fq '/pulls/1 ' "$test_dir/gh-calls"; then
    fail "an untrusted search author triggered a detail call"
fi
grep -Fq '/pulls/3 ' "$test_dir/gh-calls" || fail "a trusted search author did not trigger a detail call"
run_watch quiet "$test_dir/bad-author.state" 'PR_WATCH_TRUSTED_AUTHORS=thelarklan,,outsider'
[[ "$watch_status" -eq 2 ]] || fail "the watcher accepted invalid trusted authors"

run_watch quiet "$test_dir/bad-network-timeout.state" PR_REVIEW_NETWORK_TIMEOUT=0s
[[ "$watch_status" -eq 2 ]] || fail "the watcher accepted an invalid network timeout"

watch_timeout_log="$test_dir/watch-timeouts"
for timeout in 90s 7s 9s; do
    : >"$watch_timeout_log"
    timeout_env=()
    case "$timeout" in
        7s) timeout_env=(PR_REVIEW_NETWORK_TIMEOUT=7s) ;;
        9s) timeout_env=(PR_REVIEW_NETWORK_TIMEOUT=7s PR_WATCH_NETWORK_TIMEOUT=9s) ;;
    esac
    run_watch new-head "$test_dir/network-timeout.state" WATCH_TIMEOUT_CAPTURE="$watch_timeout_log" "${timeout_env[@]}"
    [[ "$watch_status" -eq 0 ]] || fail "watch failed with network timeout $timeout"
    grep -Fqx -- "--kill-after=15s $timeout gh search prs" "$watch_timeout_log" ||
        fail "watcher did not apply network timeout $timeout to the search"
done

run_watch ceiling "$test_dir/ceiling.state"
[[ "$watch_status" -ne 0 ]] || fail "search ceiling returned success"
grep -Fq "1000-result ceiling" "$test_dir/stderr" || fail "search truncation was silent"

# Tiered re-review tests.
cohort="larkbot-codex,larkbot-claude,larkbot-gemini"
GH_FAIL_STAGE=timeline run_watch mixed-push-dismissed-failure "$test_dir/mixed-push-dismissed.state" PR_WATCH_COHORT="$cohort"
assert_isolated_failure "push-dismissed timeline"
GH_FAIL_STAGE=commands run_watch mixed-override-failure "$test_dir/mixed-override.state" PR_WATCH_COHORT="$cohort"
assert_isolated_failure "override command"

for prose in 'Thanks @larkbot-codex for the review!' "Addressed @larkbot-codex's review note" \
    '@larkbot-codex reviewer' '/review larkbot-codex-extra'; do
    GH_COMMENT_BODY="$prose" run_watch command "$test_dir/prose.state"
    [[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "prose triggered a follow-up: $prose"
    GH_COMMENT_BODY="$prose" run_watch tiered-override "$test_dir/override-prose.state" PR_WATCH_COHORT="$cohort"
    [[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "prose woke a deferred bot: $prose"
    : >"$test_dir/prose.state"
    : >"$test_dir/override-prose.state"
done

run_watch tiered-defer "$test_dir/bad-cohort.state" 'PR_WATCH_COHORT=larkbot-codex;other'
[[ "$watch_status" -eq 2 ]] || fail "invalid cohort list was accepted"

run_watch tiered-defer "$test_dir/tiered-defer.state" PR_WATCH_COHORT="$cohort" PR_WATCH_VERBOSE=1
[[ "$watch_status" -eq 0 ]] || fail "tiered deferral watch failed"
[[ ! -s "$test_dir/stdout" ]] || fail "previously approved bot was not deferred while peer requested changes"
grep -Fq 'deferring thelarklan/repo#1 at head-one (approved head-old; waiting on larkbot-claude)' "$test_dir/stderr" ||
    fail "tiered deferral reason was not logged"

run_watch tiered-push-dismissed "$test_dir/tiered-push-dismissed.state" PR_WATCH_COHORT="$cohort" PR_WATCH_VERBOSE=1
[[ "$watch_status" -eq 0 ]] || fail "push-dismissed tiered watch failed"
[[ ! -s "$test_dir/stdout" ]] || fail "push-dismissed prior approval was not deferred while peer requested changes"

run_watch tiered-manual-dismissed "$test_dir/tiered-manual-dismissed.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "manual-dismissed tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "manually dismissed review was wrongly deferred"

run_watch tiered-first-pass "$test_dir/tiered-first-pass.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "first-pass tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "first-pass review was wrongly deferred"

run_watch tiered-self-dissent "$test_dir/tiered-self-dissent.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "self-dissent tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "dissenting reviewer was wrongly deferred"

run_watch tiered-settled "$test_dir/tiered-settled.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "settled tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "settled PR did not wake previously approved bot"

run_watch tiered-peer-commented-head "$test_dir/tiered-commented.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "peer-commented-head tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "peer COMMENTED on HEAD deadlocked deferred bot"

run_watch tiered-human-dissent "$test_dir/tiered-human.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "human-dissent tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "non-cohort human CHANGES_REQUESTED wrongly deferred bot"

override_state="$test_dir/tiered-override.state"
run_watch tiered-override "$override_state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 ]] || fail "override tiered watch failed"
[[ "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] || fail "explicit review command did not wake deferred bot"
run_watch tiered-override "$override_state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "override command woke deferred bot twice"
run_watch tiered-override-untrusted "$test_dir/tiered-override-untrusted.state" PR_WATCH_COHORT="$cohort"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "override command from an outside commenter woke deferred bot"

# Exact-head owner waiver tests.
waiver_head="abcdef0123456789abcdef0123456789abcdef01"
waiver_head_next="1234567890abcdef1234567890abcdef12345678"

# (a) Owner waiver on current head (no review & after CR dismissal) skips queueing and logs when verbose.
owner_waiver_json='[{"user":{"login":"thelarklan"},"author_association":"OWNER","body":"Note:\r\n  /Quorum WAIVE Larkbot-Codex ABCDEF0 provider outage  \r\n"}]'
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$owner_waiver_json" \
    run_watch new-head "$test_dir/waiver-owner-new.state" PR_WATCH_VERBOSE=1
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "owner waiver did not skip unreviewed PR"
grep -Fq "pr-watch: skipping thelarklan/repo#1 at $waiver_head (waived by owner)" "$test_dir/stderr" ||
    fail "verbose waiver skip message was not logged"

GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$owner_waiver_json" \
    run_watch dismissed "$test_dir/waiver-owner-dismissed.state"
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "owner waiver after dismissal did not skip PR"

# Org repo case: login in PR_WATCH_OWNER with author_association MEMBER still matches when PR_WATCH_WAIVER_OWNER is unset.
org_owner_waiver_json='[{"user":{"login":"TheLarkLan"},"author_association":"MEMBER","body":"/quorum waive larkbot-codex abcdef0 org outage"}]'
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$org_owner_waiver_json" \
    run_watch new-head "$test_dir/waiver-org-owner.state" PR_WATCH_OWNER=thelarklan,thelarklanlabs
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "PR_WATCH_OWNER login with MEMBER association did not waive PR"

# Explicit PR_WATCH_WAIVER_OWNER allowlist authorizes listed login and blocks unlisted OWNER.
explicit_waiver_json='[{"user":{"login":"alice"},"author_association":"MEMBER","body":"/quorum waive larkbot-codex abcdef0 outage"}]'
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$explicit_waiver_json" \
    run_watch new-head "$test_dir/waiver-explicit-allow.state" PR_WATCH_WAIVER_OWNER=alice
[[ "$watch_status" -eq 0 && ! -s "$test_dir/stdout" ]] || fail "PR_WATCH_WAIVER_OWNER login did not waive PR"
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$owner_waiver_json" \
    run_watch new-head "$test_dir/waiver-explicit-deny.state" PR_WATCH_WAIVER_OWNER=alice
[[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "unlisted OWNER bypassed explicit PR_WATCH_WAIVER_OWNER allowlist"

# (b) Non-owner (COLLABORATOR, CONTRIBUTOR, bot) waiver does NOT skip.
for bad_waiver_json in \
    '[{"user":{"login":"collab-user"},"author_association":"COLLABORATOR","body":"/quorum waive larkbot-codex abcdef0 outage"}]' \
    '[{"user":{"login":"contrib-user"},"author_association":"CONTRIBUTOR","body":"/quorum waive larkbot-codex abcdef0 outage"}]' \
    '[{"user":{"login":"larkbot-codex"},"author_association":"OWNER","body":"/quorum waive larkbot-codex abcdef0 self-waive"}]' \
    '[{"user":{"login":"larkbot-claude"},"author_association":"OWNER","body":"/quorum waive larkbot-codex abcdef0 peer-bot-waive"}]' \
    '[{"user":{"login":"thelarklan"},"author_association":"OWNER","body":"/quorum waive larkbot-codex abcdef0    "}]' \
    '[{"user":{"login":"thelarklan"},"author_association":"OWNER","body":"Please do not run /quorum waive larkbot-codex abcdef0 inline"}]' \
    '[{"user":{"login":"thelarklan"},"author_association":"OWNER","body":"Normal review comment\nSecond line"}]'; do
    GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$bad_waiver_json" \
        run_watch new-head "$test_dir/waiver-untrusted.state"
    [[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
        fail "invalid or untrusted waiver wrongly skipped PR: $bad_waiver_json"
done

# (c) New commit pushed invalidates waiver.
GH_PR1_HEAD="$waiver_head_next" GH_WAIVER_COMMENTS_JSON="$owner_waiver_json" \
    run_watch new-head "$test_dir/waiver-new-head.state"
[[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "stale waiver for older head suppressed review on new head"

# (d) Active undismissed CHANGES_REQUESTED on older commit is NOT skipped by waiver.
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$owner_waiver_json" \
    run_watch active-cr-old "$test_dir/waiver-active-cr.state"
[[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "waiver skipped bot with active undismissed CHANGES_REQUESTED"

# (e) Waiver targeting another bot does NOT skip larkbot-codex.
other_bot_waiver_json='[{"user":{"login":"thelarklan"},"author_association":"OWNER","body":"/quorum waive larkbot-gemini abcdef0 outage"}]'
GH_PR1_HEAD="$waiver_head" GH_WAIVER_COMMENTS_JSON="$other_bot_waiver_json" \
    run_watch new-head "$test_dir/waiver-other-bot.state"
[[ "$watch_status" -eq 0 && "$(cat "$test_dir/stdout")" == "thelarklan/repo#1" ]] ||
    fail "waiver targeting larkbot-gemini wrongly skipped larkbot-codex"

# (f) Invalid or explicitly empty PR_WATCH_WAIVER_OWNER exits 2.
run_watch new-head "$test_dir/bad-waiver-owner.state" 'PR_WATCH_WAIVER_OWNER=thelarklan;bad'
[[ "$watch_status" -eq 2 ]] || fail "invalid PR_WATCH_WAIVER_OWNER was accepted"
run_watch new-head "$test_dir/empty-waiver-owner.state" 'PR_WATCH_WAIVER_OWNER='
[[ "$watch_status" -eq 2 ]] || fail "explicitly empty PR_WATCH_WAIVER_OWNER was accepted"

# Waiver comment API failure isolates per-PR.
GH_FAIL_STAGE=waivers run_watch mixed-waiver-failure "$test_dir/mixed-waiver.state"
assert_isolated_failure "waiver comment"

printf 'pr-watch tests passed\n'
