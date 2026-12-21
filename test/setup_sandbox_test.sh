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
smoke_bin="$project_dir/scripts/smoke-sandbox-3uid.sh"

[[ -x "$setup_bin" ]] || fail "scripts/setup-sandbox.sh must exist and be executable"
[[ -x "$runner_bin" ]] || fail "bin/pr-review-sandbox-run must exist and be executable"
[[ -x "$smoke_bin" ]] || fail "scripts/smoke-sandbox-3uid.sh must exist and be executable"
"$smoke_bin" --help >/dev/null 2>&1 || fail "scripts/smoke-sandbox-3uid.sh --help failed"

# 1. --dry-run renders atomic nftables rules, dedicated proxy storage, root verifier, and narrow sudoers.
plan=$("$setup_bin" --bot-user codex --repo-dir /home/codex/projects/repos/pr-review --dry-run)
assert_contains "$plan" 'useradd --system --shell /usr/sbin/nologin --create-home pr-review-sandbox' \
    "dry-run missing sandbox user creation"
assert_contains "$plan" 'useradd --system --shell /usr/sbin/nologin --create-home pr-review-proxy' \
    "dry-run missing proxy user creation"
assert_contains "$plan" 'install -d -o codex -g pr-review-sandbox -m 2750 /var/tmp/pr-review-sandbox' \
    "dry-run missing setgid 2750 on sandbox work base"
assert_contains "$plan" 'install -d -o pr-review-proxy -g pr-review-proxy -m 0700 /var/lib/pr-review-proxy /var/lib/pr-review-proxy/cache' \
    "dry-run missing proxy state/cache dir provisioning"
assert_contains "$plan" 'install -d -o pr-review-proxy -g pr-review-proxy -m 0700 /etc/pr-review-proxy' \
    "dry-run missing proxy secret dir provisioning"
assert_contains "$plan" 'Defaults:codex !requiretty, !use_pty' \
    "dry-run missing !use_pty sudoers default"
assert_contains "$plan" 'codex ALL=(pr-review-sandbox) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-sandbox-run' \
    "dry-run missing narrow sandbox runner sudoers entry"
assert_contains "$plan" 'codex ALL=(pr-review-proxy) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-proxy' \
    "dry-run missing narrow proxy sudoers entry"
assert_contains "$plan" 'codex ALL=(root) NOPASSWD: /usr/bin/pkill -9 -u pr-review-sandbox' \
    "dry-run missing narrow pkill teardown sudoers entry"
assert_contains "$plan" 'codex ALL=(root) NOPASSWD: /usr/local/libexec/pr-review-sandbox-check ""' \
    "dry-run missing argument-restricted root verifier sudoers entry"
assert_not_contains "$plan" 'NOPASSWD: ALL' "sudoers must never grant NOPASSWD: ALL"
assert_not_contains "$plan" 'ALL=(ALL)' "sudoers must never grant ALL=(ALL)"
assert_contains "$plan" 'flush table inet pr_review_sandbox' "dry-run missing atomic nftables flush"
assert_contains "$plan" 'table inet pr_review_sandbox {' "dry-run missing nftables table"
assert_contains "$plan" 'meta skuid' "dry-run missing nftables meta skuid match"
assert_contains "$plan" 'ip daddr 127.0.0.0/8 accept' "dry-run missing IPv4 loopback accept rule"
assert_contains "$plan" 'ip6 daddr ::1 accept' "dry-run missing IPv6 loopback accept rule"
assert_contains "$plan" 'drop' "dry-run missing non-loopback drop rule"

# 2. Unsafe, root, or overlapping usernames and unsafe --repo-dir must be rejected with exit 2.
for bad_user in 'BadUser' 'codex;rm' 'two words' '../root' '123user' 'root'; do
    status=0
    "$setup_bin" --bot-user "$bad_user" --dry-run >"$test_dir/bad.out" 2>"$test_dir/bad.err" || status=$?
    assert_eq "$status" 2 "unsafe/root --bot-user '$bad_user' must exit 2"
done

for bad_user in 'BAD' 'sand;box' 'root'; do
    status=0
    "$setup_bin" --bot-user codex --sandbox-user "$bad_user" --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "unsafe/root --sandbox-user '$bad_user' must exit 2"
    status=0
    "$setup_bin" --bot-user codex --proxy-user "$bad_user" --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "unsafe/root --proxy-user '$bad_user' must exit 2"
done

# Overlapping identities must exit 2.
for overlap_args in \
    "--bot-user codex --sandbox-user codex --proxy-user pr-review-proxy" \
    "--bot-user codex --sandbox-user pr-review-sandbox --proxy-user codex" \
    "--bot-user codex --sandbox-user shared --proxy-user shared"; do
    status=0
    # shellcheck disable=SC2086
    "$setup_bin" $overlap_args --dry-run >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "overlapping identities '$overlap_args' must exit 2"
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

# 4. --check passes with distinct nonzero UIDs, mode-0440 sudoers, and effective nftables output hook.
fake_bin_ok="$test_dir/fake-bin-ok"
mkdir -p "$fake_bin_ok"
cat >"$fake_bin_ok/id" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-u" && "$2" == "pr-review-sandbox" ]]; then
    printf '%s\n' "${FAKE_SANDBOX_UID:-998}"
    exit 0
fi
if [[ "$1" == "-u" && "$2" == "pr-review-proxy" ]]; then
    printf '%s\n' "${FAKE_PROXY_UID:-997}"
    exit 0
fi
exit 1
EOF
cat >"$fake_bin_ok/nft" <<'EOF'
#!/usr/bin/env bash
case "${FAKE_NFT_MODE:-ok}" in
    ok)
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
        exit 0
        ;;
    ok-filter-prio)
        cat <<'NFT'
table inet pr_review_sandbox {
    chain output {
        type filter hook output priority filter; policy accept;
        meta skuid 998 oifname "lo" accept
        meta skuid 998 ip daddr 127.0.0.0/8 accept
        meta skuid 998 ip6 daddr ::1 accept
        meta skuid 998 drop
    }
}
NFT
        exit 0
        ;;
    no-hook)
        cat <<'NFT'
table inet pr_review_sandbox {
    chain output {
        meta skuid 998 ip daddr 127.0.0.0/8 accept
        meta skuid 998 ip6 daddr ::1 accept
        meta skuid 998 drop
    }
}
NFT
        exit 0
        ;;
    broad-accept)
        cat <<'NFT'
table inet pr_review_sandbox {
    chain output {
        type filter hook output priority 0; policy accept;
        meta skuid 998 accept
        meta skuid 998 ip daddr 127.0.0.0/8 accept
        meta skuid 998 ip6 daddr ::1 accept
        meta skuid 998 drop
    }
}
NFT
        exit 0
        ;;
    predicated-drop)
        cat <<'NFT'
table inet pr_review_sandbox {
    chain output {
        type filter hook output priority 0; policy accept;
        meta skuid 998 oifname "lo" accept
        meta skuid 998 ip daddr 127.0.0.0/8 accept
        meta skuid 998 ip6 daddr ::1 accept
        meta skuid 998 tcp dport 80 drop
    }
}
NFT
        exit 0
        ;;
    eperm)
        printf 'Error: Operation not permitted\n' >&2
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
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

status=0
check_ok_prio=$(PATH="$fake_bin_ok:/usr/bin:/bin" FAKE_NFT_MODE=ok-filter-prio \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 0 "--check must accept nftables symbolic priority filter: $check_ok_prio"

# Missing output hook, broad accept, and predicated drop must all fail --check.
for bad_nft_mode in no-hook broad-accept predicated-drop; do
    status=0
    bad_out=$(PATH="$fake_bin_ok:/usr/bin:/bin" FAKE_NFT_MODE="$bad_nft_mode" \
        PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
        "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
    assert_eq "$status" 1 "--check must reject malformed nftables ruleset ($bad_nft_mode): $bad_out"
done

# Permission denied querying nftables must be reported explicitly instead of missing rules.
status=0
eperm_out=$(PATH="$fake_bin_ok:/usr/bin:/bin" FAKE_NFT_MODE=eperm \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check with EPERM must exit 1"
assert_contains "$eperm_out" 'permission denied' "--check did not distinguish EPERM from missing rules"

# Overlapping UIDs or UID 0 must fail --check.
status=0
dup_uid_out=$(PATH="$fake_bin_ok:/usr/bin:/bin" FAKE_PROXY_UID=998 \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check with overlapping UIDs must exit 1"
assert_contains "$dup_uid_out" 'share uid' "--check did not report overlapping UIDs"

# Dual-stack iptables fallback requires BOTH iptables and ip6tables when IPv6 is enabled.
fake_ipt_bin="$test_dir/fake-ipt-bin"
mkdir -p "$fake_ipt_bin"
cp "$fake_bin_ok/id" "$fake_ipt_bin/id"
cat >"$fake_ipt_bin/nft" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$fake_ipt_bin/iptables" <<'EOF'
#!/usr/bin/env bash
case "${FAKE_IPT_PRIOR_JUMP:-0}" in
    1)
        printf '%s\n' '-P OUTPUT ACCEPT' '-A OUTPUT -j CUSTOM_ALLOW' '-A OUTPUT ! -o lo -m owner --uid-owner 998 -j DROP'
        ;;
    2)
        printf '%s\n' '-P OUTPUT ACCEPT' '-A OUTPUT -m owner ! --uid-owner 1000 -j ACCEPT' '-A OUTPUT ! -o lo -m owner --uid-owner 998 -j DROP'
        ;;
    *)
        printf '%s\n' '-P OUTPUT ACCEPT' '-A OUTPUT ! -o lo -m owner --uid-owner 998 -j DROP'
        ;;
esac
EOF
cat >"$fake_ipt_bin/ip6tables" <<'EOF'
#!/usr/bin/env bash
if [[ "${FAKE_IP6_RULE:-0}" == "1" ]]; then
    printf '%s\n' '-P OUTPUT ACCEPT' '-A OUTPUT ! -o lo -m owner --uid-owner 998 -j DROP'
else
    printf '%s\n' '-P OUTPUT ACCEPT'
fi
EOF
chmod +x "$fake_ipt_bin"/*
fake_ipv6_proc="$test_dir/if_inet6"
printf '00000000000000000000000000000001 01 80 10 80 lo\n' >"$fake_ipv6_proc"

status=0
ipt_v4_only=$(PATH="$fake_ipt_bin:/usr/bin:/bin" FAKE_IP6_RULE=0 \
    PR_REVIEW_SANDBOX_IPV6_PROC="$fake_ipv6_proc" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check must fail when IPv6 is active but ip6tables rule is missing: $ipt_v4_only"

for bad_ipt_mode in 1 2; do
    status=0
    ipt_jump=$(PATH="$fake_ipt_bin:/usr/bin:/bin" FAKE_IP6_RULE=1 FAKE_IPT_PRIOR_JUMP="$bad_ipt_mode" \
        PR_REVIEW_SANDBOX_IPV6_PROC="$fake_ipv6_proc" \
        PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
        "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
    assert_eq "$status" 1 "--check must reject unsafe earlier iptables rule (mode $bad_ipt_mode): $ipt_jump"
done

status=0
ipt_dual=$(PATH="$fake_ipt_bin:/usr/bin:/bin" FAKE_IP6_RULE=1 \
    PR_REVIEW_SANDBOX_IPV6_PROC="$fake_ipv6_proc" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 0 "--check with dual-stack iptables+ip6tables must pass: $ipt_dual"
assert_contains "$ipt_dual" 'iptables + ip6tables' "dual-stack message missing"

# Broad sudoers permissions (0644) must fail --check.
chmod 0644 "$sudoers_ok"
status=0
check_perm=$(PATH="$fake_bin_ok:/usr/bin:/bin" \
    PR_REVIEW_SANDBOX_SUDOERS_FILE="$sudoers_ok" \
    "$setup_bin" --check --sandbox-user pr-review-sandbox --proxy-user pr-review-proxy 2>&1) || status=$?
assert_eq "$status" 1 "--check with mode-0644 sudoers must exit 1"
assert_contains "$check_perm" 'FAIL sudoers' "--check did not report bad sudoers mode"

# 5. bin/pr-review-sandbox-run enforces env allowlist, placeholder API keys, --prepare, and --cleanup.
run_cwd="$test_dir/run-cwd"
mkdir -p "$run_cwd"
env_out=$(GH_TOKEN=secret-gh ANTHROPIC_API_KEY=secret-anth \
    "$runner_bin" --chdir "$run_cwd" --env "PATH=$PATH" --env "HOME=$run_cwd" --env "LC_ALL=C" \
    --env "CARGO_TARGET_DIR=$run_cwd/cargo-target" \
    --env "CODEX_API_KEY=pr-review-proxy-placeholder" -- \
    bash -c 'pwd; env | sort')
assert_contains "$env_out" "$run_cwd" "sandbox-run did not switch to --chdir"
assert_contains "$env_out" "HOME=$run_cwd" "sandbox-run did not set allowlisted HOME"
assert_contains "$env_out" "CARGO_TARGET_DIR=$run_cwd/cargo-target" "sandbox-run did not set allowlisted CARGO_TARGET_DIR"
assert_contains "$env_out" "CODEX_API_KEY=pr-review-proxy-placeholder" "sandbox-run did not pass placeholder key"
assert_not_contains "$env_out" 'GH_TOKEN' "sandbox-run leaked GH_TOKEN"
assert_not_contains "$env_out" 'ANTHROPIC_API_KEY' "sandbox-run leaked ANTHROPIC_API_KEY"

for forbidden_env in "GH_TOKEN=abc" "OPENAI_API_KEY=sk-real" "CODEX_API_KEY=sk-real" "LD_PRELOAD=/tmp/evil.so"; do
    status=0
    "$runner_bin" --chdir "$run_cwd" --env "$forbidden_env" -- true >/dev/null 2>&1 || status=$?
    assert_eq "$status" 2 "sandbox-run must reject disallowed --env '$forbidden_env'"
done

# Test --prepare (with git bundle + --gemini-cli-home) and --cleanup (including mode-0000 nested dir).
seed_repo="$test_dir/seed"
git init -q -b main "$seed_repo"
git -C "$seed_repo" config user.email "test@example.invalid"
git -C "$seed_repo" config user.name "Test"
printf 'hello\n' >"$seed_repo/a.txt"
git -C "$seed_repo" add a.txt
git -C "$seed_repo" commit -q -m "init"
seed_sha=$(git -C "$seed_repo" rev-parse HEAD)
git -C "$seed_repo" update-ref refs/pr-review/bases/7 "$seed_sha"
git -C "$seed_repo" update-ref refs/pr-review/heads/7 "$seed_sha"

sb_item="$test_dir/sandbox.unit123"
mkdir -p "$sb_item"
git -C "$seed_repo" bundle create "$sb_item/pr.bundle" refs/pr-review/bases/7 refs/pr-review/heads/7 >/dev/null 2>&1

printf '# Snapshot\nprior finding\n' >"$sb_item/pr-context.in"
"$runner_bin" --prepare "$sb_item" --bundle "$sb_item/pr.bundle" --number 7 --head "$seed_sha" --pr-context "$sb_item/pr-context.in" --gemini-cli-home
rm -f -- "$sb_item/pr.bundle" "$sb_item/pr-context.in"
assert_eq "$(git -C "$sb_item/repo" rev-parse HEAD)" "$seed_sha" "--prepare did not check out bundle head"
[[ -f "$sb_item/home/.gemini-cli-home/.gemini/settings.json" ]] || fail "--prepare --gemini-cli-home did not write settings.json"
[[ -f "$sb_item/tmp/pr-context.md" ]] || fail "--prepare --pr-context did not install tmp/pr-context.md"
assert_eq "$(stat -c %a -- "$sb_item/tmp/pr-context.md")" "444" "pr-context.md must have read-only mode 444"

mkdir -p "$sb_item/tmp/locked/deep"
printf 'secret' >"$sb_item/tmp/locked/deep/f"
chmod 0000 "$sb_item/tmp/locked/deep/f" "$sb_item/tmp/locked/deep" "$sb_item/tmp/locked"

"$runner_bin" --cleanup "$sb_item"
rmdir "$sb_item" || fail "--cleanup left files behind inside $sb_item"

printf 'setup_sandbox_test.sh: all tests passed\n'
