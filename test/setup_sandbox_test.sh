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
    local actual="$1" expected="$2" message="$3"
    if [[ "$actual" != "$expected" ]]; then
        printf 'expected: %s\nactual:   %s\n' "$expected" "$actual" >&2
        fail "$message"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        printf 'output:\n%s\n' "$haystack" >&2
        fail "$message"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        printf 'output:\n%s\n' "$haystack" >&2
        fail "$message"
    fi
}

setup_bin="$project_dir/scripts/setup-sandbox.sh"
runner_bin="$project_dir/bin/pr-review-sandbox-run"

[[ -x "$setup_bin" ]] || fail "scripts/setup-sandbox.sh must exist and be executable"
[[ -x "$runner_bin" ]] || fail "bin/pr-review-sandbox-run must exist and be executable"

# 1. --dry-run renders valid nftables UID loopback-only rules and narrow sudoers without command ALL wildcard.
plan=$("$setup_bin" --bot-user codex --repo-dir /home/codex/projects/repos/pr-review --dry-run)
assert_contains "$plan" 'useradd --system --shell /usr/sbin/nologin --create-home pr-review-sandbox' \
    "dry-run missing sandbox user creation"
assert_contains "$plan" 'useradd --system --shell /usr/sbin/nologin --create-home pr-review-proxy' \
    "dry-run missing proxy user creation"
assert_contains "$plan" 'codex ALL=(pr-review-sandbox) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-sandbox-run' \
    "dry-run missing narrow sandbox runner sudoers entry"
assert_contains "$plan" 'codex ALL=(pr-review-proxy) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-proxy' \
    "dry-run missing narrow proxy sudoers entry"
assert_contains "$plan" 'codex ALL=(root) NOPASSWD: /usr/bin/pkill -9 -u pr-review-sandbox' \
    "dry-run missing narrow pkill teardown sudoers entry"
assert_not_contains "$plan" 'NOPASSWD: ALL' "sudoers must never grant NOPASSWD: ALL"
assert_not_contains "$plan" 'ALL=(ALL)' "sudoers must never grant ALL=(ALL)"
assert_contains "$plan" 'table inet pr_review_sandbox' "dry-run missing nftables table"
assert_contains "$plan" 'meta skuid' "dry-run missing nftables meta skuid match"
assert_contains "$plan" 'ip daddr 127.0.0.0/8 accept' "dry-run missing IPv4 loopback accept rule"
assert_contains "$plan" 'ip6 daddr ::1 accept' "dry-run missing IPv6 loopback accept rule"
assert_contains "$plan" 'drop' "dry-run missing non-loopback drop rule"

# 2. Unsafe usernames or relative/unsafe --repo-dir must be rejected with exit 2.
for bad_user in 'BadUser' 'codex;rm' 'two words' '../root' '123user'; do
    status=0
    "$setup_bin" --bot-user "$bad_user" --dry-run >"$test_dir/bad.out" 2>"$test_dir/bad.err" || status=$?
    assert_eq "$status" 2 "unsafe --bot-user '$bad_user' must exit 2"
done

for bad_user in 'BAD' 'sand;box'; do
    status=0
    "$setup_bin" --bot-user codex --sandbox-user "$bad_user" --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "unsafe --sandbox-user '$bad_user' must exit 2"
    status=0
    "$setup_bin" --bot-user codex --proxy-user "$bad_user" --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "unsafe --proxy-user '$bad_user' must exit 2"
done

for bad_dir in 'relative/path' '/home/codex;id' '/home/codex/../etc' '/home/codex/with space'; do
    status=0
    "$setup_bin" --bot-user codex --repo-dir "$bad_dir" --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "unsafe --repo-dir '$bad_dir' must exit 2"
done

# Missing --bot-user outside --check must exit 2.
status=0
"$setup_bin" --dry-run >/dev/null 2>&1 || status=$?
assert_eq "$status" 2 "missing --bot-user must exit 2"

# 3. --check reports missing users, sudoers, and firewall rules cleanly without modifying host state.
fake_bin_fail="$test_dir/fake-bin-fail"
mkdir -p "$fake_bin_fail"
cat >"$fake_bin_fail/id" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$fake_bin_fail/nft" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$fake_bin_fail/iptables" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$fake_bin_fail"/*

status=0
check_fail=$(PATH="$fake_bin_fail:/usr/bin:/bin" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$test_dir/missing-sudoers" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check with missing components must exit 1"
assert_contains "$check_fail" 'FAIL' "--check failure output missing FAIL lines"

# 4. --check passes when users, mode-0440 sudoers, and nftables table are present.
fake_bin_ok="$test_dir/fake-bin-ok"
mkdir -p "$fake_bin_ok"
cat >"$fake_bin_ok/id" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-u" && "$2" == "pr-review-sandbox" ]]; then
    printf '998\n'
    exit 0
fi
if [[ "$1" == "-u" && "$2" == "pr-review-proxy" ]]; then
    printf '997\n'
    exit 0
fi
exit 1
EOF
cat >"$fake_bin_ok/nft" <<'EOF'
#!/usr/bin/env bash
cat <<'NFT'
table inet pr_review_sandbox {
    chain output {
        type filter hook output priority 0; policy accept;
        meta skuid 998 oifname "lo" accept
        meta skuid 998 ip daddr 127.0.0.0/8 accept
        meta skuid 998 ip6 daddr ::1 accept
        meta skuid 998 drop
    }
}
NFT
EOF
chmod +x "$fake_bin_ok"/*

sudoers_ok="$test_dir/pr-review-sandbox.sudoers"
printf 'codex ALL=(pr-review-sandbox) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-sandbox-run\n' >"$sudoers_ok"
chmod 0440 "$sudoers_ok"

status=0
check_ok=$(PATH="$fake_bin_ok:/usr/bin:/bin" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 0 "--check with valid fixtures must exit 0: $check_ok"
assert_contains "$check_ok" 'OK ' "--check success output missing OK lines"
assert_not_contains "$check_ok" 'FAIL' "--check success output must not contain FAIL"

# Broad sudoers permissions (0644) must fail --check.
chmod 0644 "$sudoers_ok"
status=0
check_perm=$(PATH="$fake_bin_ok:/usr/bin:/bin" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check with mode-0644 sudoers must exit 1"
assert_contains "$check_perm" 'FAIL sudoers' "--check did not report bad sudoers mode"

# 5. bin/pr-review-sandbox-run strips ambient environment and sets working directory + allowlisted env.
run_cwd="$test_dir/run-cwd"
mkdir -p "$run_cwd"
env_out=$(GH_TOKEN=secret-gh ANTHROPIC_API_KEY=secret-anth \
    "$runner_bin" --chdir "$run_cwd" --env "PATH=$PATH" --env "HOME=$run_cwd" --env "LC_ALL=C" -- \
    bash -c 'pwd; env | sort')
assert_contains "$env_out" "$run_cwd" "sandbox-run did not switch to --chdir"
assert_contains "$env_out" "HOME=$run_cwd" "sandbox-run did not set allowlisted HOME"
assert_not_contains "$env_out" 'GH_TOKEN' "sandbox-run leaked GH_TOKEN"
assert_not_contains "$env_out" 'ANTHROPIC_API_KEY' "sandbox-run leaked ANTHROPIC_API_KEY"

printf 'setup_sandbox_test.sh: all tests passed\n'
