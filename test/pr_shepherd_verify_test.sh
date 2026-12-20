#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local haystack="$1" needle="$2" msg="$3"
    if ! grep -Fq -- "$needle" <<<"$haystack"; then
        fail "$msg (missing: $needle)"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="$3"
    if grep -Fq -- "$needle" <<<"$haystack"; then
        fail "$msg (unexpected: $needle)"
    fi
}

stub_bin="$test_dir/bin"
work_base="$test_dir/work-base"
mkdir -p -- "$stub_bin" "$work_base"

sudo_log="$test_dir/sudo.log"
check_bin="$test_dir/sandbox-check"
pkill_bin="$stub_bin/pkill"

cat >"$check_bin" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${CHECK_MODE:-ok}" == "fail" ]]; then
    printf 'FAIL firewall  egress rule missing\n'
    exit 1
fi
if [[ "${CHECK_MODE:-ok}" == "no-fw" ]]; then
    printf 'OK   identity  bot=thelarklan:1000 sandbox=pr-review-sandbox:999 proxy=pr-review-proxy:996\n'
    exit 0
fi
printf 'OK   identity  bot=thelarklan:1000 sandbox=pr-review-sandbox:999 proxy=pr-review-proxy:996\n'
printf 'OK   firewall  nftables table inet pr_review_sandbox active for uid 999\n'
EOF
chmod 0755 "$check_bin"

cat >"$pkill_bin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 0755 "$pkill_bin"

# Stub chgrp so tests run without root/pr-review-sandbox group membership.
cat >"$stub_bin/chgrp" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 0755 "$stub_bin/chgrp"

# Stub sudo: logs exact invocations and executes the target command locally.
cat >"$stub_bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$SUDO_LOG"
[[ "${1:-}" == "-n" ]] && shift
if [[ "${1:-}" == "-u" ]]; then
    shift 2
fi
[[ "${1:-}" == "--" ]] && shift
exec "$@"
EOF
chmod 0755 "$stub_bin/sudo"

# Seed a bare repo and a LINKED worktree (where .git is a gitdir pointer file).
seed_origin="$test_dir/origin"
bare_repo="$test_dir/bare.git"
linked_wt="$test_dir/linked-wt"

git init -q -b main "$seed_origin"
git -C "$seed_origin" config user.email "test@example.invalid"
git -C "$seed_origin" config user.name "Test"
cat >"$seed_origin/check.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
grep -Fxq 'GOOD' value.txt
EOF
chmod 0755 "$seed_origin/check.sh"
printf 'GOOD\n' >"$seed_origin/value.txt"
git -C "$seed_origin" add check.sh value.txt
git -C "$seed_origin" commit -q -m "initial passing commit"
base_sha=$(git -C "$seed_origin" rev-parse HEAD)

git clone -q --bare "$seed_origin" "$bare_repo"
git -C "$bare_repo" worktree add -q -b pr-50 "$linked_wt" "$base_sha"
[[ -f "$linked_wt/.git" ]] || fail "expected linked worktree .git file"

run_verify() {
    env \
        PATH="$stub_bin:$PATH" \
        SUDO_LOG="$sudo_log" \
        PR_REVIEW_SUDO_BIN="$stub_bin/sudo" \
        PR_REVIEW_PKILL_BIN="$pkill_bin" \
        PR_REVIEW_SANDBOX_WORK_BASE="$work_base" \
        PR_REVIEW_SANDBOX_CHECK_BIN="$check_bin" \
        GH_TOKEN="secret-gh-token-123" \
        GITHUB_TOKEN="secret-github-token-456" \
        PR_SHEPHERD_WEBHOOK_SECRET="secret-webhook-789" \
        "$project_dir/bin/pr-shepherd-verify" \
        --worktree "$linked_wt" \
        --base "$base_sha" \
        --number 50 \
        --repo-dir "$project_dir" \
        -- "$@"
}

# 1. Fail closed when sandbox verifier fails; must not execute checkout command.
: >"$sudo_log"
marker="$test_dir/should-not-exist"
rc=0
CHECK_MODE=fail run_verify bash -c "touch '$marker'" >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected nonzero exit when sandbox verifier fails"
[[ ! -e "$marker" ]] || fail "verification command executed despite failed sandbox verifier"

# 2. Fail closed when firewall OK line is missing.
rc=0
CHECK_MODE=no-fw run_verify true >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected nonzero exit when firewall OK is missing"

# 3. Clean linked worktree passes, scrubs secrets, uses absolute sandbox-run path, and cleans up.
: >"$sudo_log"
# shellcheck disable=SC2016 # Variables expand inside the sandboxed subshell.
out=$(run_verify bash -c '
    set -euo pipefail
    bash ./check.sh
    printf "ENV_CHECK GH=%s GITHUB=%s WEBHOOK=%s\n" \
        "${GH_TOKEN:-unset}" "${GITHUB_TOKEN:-unset}" "${PR_SHEPHERD_WEBHOOK_SECRET:-unset}"
')
assert_contains "$out" "ENV_CHECK GH=unset GITHUB=unset WEBHOOK=unset" "secrets leaked into sandboxed verify env"

sudo_calls=$(<"$sudo_log")
assert_contains "$sudo_calls" "-n -u pr-review-sandbox -- $project_dir/bin/pr-review-sandbox-run --prepare " "missing absolute sandbox-run --prepare call"
assert_contains "$sudo_calls" "-n -u pr-review-sandbox -- $project_dir/bin/pr-review-sandbox-run --chdir " "missing absolute sandbox-run exec call"
assert_contains "$sudo_calls" "-n $pkill_bin -9 -u pr-review-sandbox" "missing pkill orphan teardown"
assert_contains "$sudo_calls" "-n -u pr-review-sandbox -- $project_dir/bin/pr-review-sandbox-run --cleanup " "missing sudo sandbox-run --cleanup call"

[[ -z "$(ls -A "$work_base")" ]] || fail "work_base not cleaned up after passing verify"
if git -C "$linked_wt" show-ref --verify --quiet refs/pr-review/heads/50 ||
    git -C "$linked_wt" show-ref --verify --quiet refs/pr-review/bases/50; then
    fail "temporary refs/pr-review/* refs were not deleted"
fi

# 4. Working-tree snapshot test: uncommitted failing edit fails even though HEAD passes,
#    and HEAD + real index remain completely untouched.
before_head=$(git -C "$linked_wt" rev-parse HEAD)
before_status_tracked=$(git -C "$linked_wt" diff --cached --name-only)
printf 'BROKEN\n' >"$linked_wt/value.txt"
printf 'UNTRACKED_PAYLOAD\n' >"$linked_wt/untracked.txt"

: >"$sudo_log"
rc=0
run_verify bash ./check.sh >/dev/null 2>&1 || rc=$?
(( rc != 0 )) || fail "expected failing uncommitted working-tree edit to fail verification"

# Verify untracked file IS present inside the snapshot checkout too.
untracked_out=$(run_verify cat untracked.txt)
[[ "$untracked_out" == "UNTRACKED_PAYLOAD" ]] || fail "untracked file missing from snapshot (got: $untracked_out)"

# Confirm HEAD and real staging index were NOT mutated, and temp refs/dirs cleaned up after failure.
after_head=$(git -C "$linked_wt" rev-parse HEAD)
after_status_tracked=$(git -C "$linked_wt" diff --cached --name-only)
[[ "$before_head" == "$after_head" ]] || fail "HEAD changed during verify"
[[ "$before_status_tracked" == "$after_status_tracked" ]] || fail "real git index was mutated during verify"
[[ -z "$(ls -A "$work_base")" ]] || fail "work_base not cleaned up after failing verify"
if git -C "$linked_wt" show-ref --verify --quiet refs/pr-review/heads/50 ||
    git -C "$linked_wt" show-ref --verify --quiet refs/pr-review/bases/50; then
    fail "temporary refs/pr-review/* refs leaked after failing verify"
fi

printf 'pr_shepherd_verify_test.sh: all tests passed\n'
