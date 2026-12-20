#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd -- "$script_dir/.." && pwd)

usage() {
    printf 'usage: %s [--sandbox-user USER] [--proxy-user USER] [--work-base DIR] [--check-bin PATH] [--proxy-secret-file FILE] [--skip-egress-probe]\n' "$0" >&2
}

sandbox_user="pr-review-sandbox"
proxy_user="pr-review-proxy"
work_base="${PR_REVIEW_SANDBOX_WORK_BASE:-/var/tmp/pr-review-sandbox}"
check_bin="${PR_REVIEW_SANDBOX_CHECK_BIN:-/usr/local/libexec/pr-review-sandbox-check}"
proxy_state_dir="${PR_REVIEW_PROXY_STATE_DIR:-/var/lib/pr-review-proxy}"
proxy_secret_file="${PR_REVIEW_PROXY_SECRET_ENV_FILE:-/etc/pr-review-proxy/secrets.env}"
sudo_bin="${PR_REVIEW_SUDO_BIN:-sudo}"
skip_egress_probe=0

while (($# > 0)); do
    case "$1" in
        --sandbox-user)
            (($# >= 2)) || { usage; exit 2; }
            sandbox_user="$2"
            shift 2
            ;;
        --proxy-user)
            (($# >= 2)) || { usage; exit 2; }
            proxy_user="$2"
            shift 2
            ;;
        --work-base)
            (($# >= 2)) || { usage; exit 2; }
            work_base="$2"
            shift 2
            ;;
        --check-bin)
            (($# >= 2)) || { usage; exit 2; }
            check_bin="$2"
            shift 2
            ;;
        --proxy-secret-file)
            (($# >= 2)) || { usage; exit 2; }
            proxy_secret_file="$2"
            shift 2
            ;;
        --skip-egress-probe)
            skip_egress_probe=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done

fail() {
    printf 'FAIL %s\n' "$*" >&2
    exit 1
}

ok() {
    printf 'OK   %s\n' "$*"
}

tmp_dir=$(mktemp -d)
item_dir=""
proxy_pid=""
proxy_ctl_fd=""

cleanup() {
    if [[ -n "$proxy_ctl_fd" ]]; then
        exec {proxy_ctl_fd}>&- 2>/dev/null || true
        proxy_ctl_fd=""
    fi
    if [[ -n "$proxy_pid" ]]; then
        wait "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
    fi
    if [[ -n "$item_dir" && -d "$item_dir" ]]; then
        "$sudo_bin" -n /usr/bin/pkill -9 -u "$sandbox_user" >/dev/null 2>&1 || true
        "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" --cleanup "$item_dir" >/dev/null 2>&1 || true
        rm -rf -- "$item_dir" 2>/dev/null || true
    fi
    rm -rf -- "$tmp_dir"
}
trap cleanup EXIT

# 1. Root-owned sandbox verifier via sudo -n.
if ! verify_out=$("$sudo_bin" -n "$check_bin" 2>&1); then
    fail "verifier: $check_bin failed: $verify_out"
fi
ok "verifier  root verifier passed via sudo -n"

# 2. Cross-UID proxy startup, stdout readiness, and stdin-EOF shutdown.
proxy_ctl="$tmp_dir/proxy.ctl"
proxy_ready="$tmp_dir/proxy.ready"
proxy_err="$tmp_dir/proxy.err"
mkfifo -m 600 "$proxy_ctl"
: >"$proxy_ready"
chmod 0600 "$proxy_ready"
: >"$proxy_err"
chmod 0600 "$proxy_err"
exec {proxy_ctl_fd}<>"$proxy_ctl"

(
    exec {proxy_ctl_fd}>&-
    exec "$sudo_bin" -n -u "$proxy_user" -- "$repo_dir/bin/pr-review-proxy" \
        --host 127.0.0.1 \
        --port 0 \
        --log-file "$proxy_state_dir/proxy.jsonl" \
        --cache-dir "$proxy_state_dir/cache" \
        --secret-env-file "$proxy_secret_file" \
        --allow-route pypi \
        --exit-on-stdin-eof
) <"$proxy_ctl" >"$proxy_ready" 2>"$proxy_err" &
proxy_pid=$!

proxy_port=""
for _ in $(seq 1 100); do
    if [[ -s "$proxy_ready" ]]; then
        proxy_port=$(sed -n 's/^PORT=//p' "$proxy_ready" | head -n 1 || true)
        [[ "$proxy_port" =~ ^[1-9][0-9]*$ ]] && break
    fi
    kill -0 "$proxy_pid" 2>/dev/null || break
    sleep 0.05
done
[[ "$proxy_port" =~ ^[1-9][0-9]*$ ]] || fail "proxy: failed to become ready ($(cat "$proxy_err"))"

disabled_code=$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${proxy_port}/openai/v1/responses" -X POST -d '{}')
[[ "$disabled_code" == "403" ]] || fail "proxy: expected 403 on disabled route, got $disabled_code"

exec {proxy_ctl_fd}>&-
proxy_ctl_fd=""
for _ in $(seq 1 40); do
    kill -0 "$proxy_pid" 2>/dev/null || break
    sleep 0.05
done
if kill -0 "$proxy_pid" 2>/dev/null; then
    fail "proxy: did not exit on stdin EOF"
fi
wait "$proxy_pid" 2>/dev/null || true
proxy_pid=""
ok "proxy     started as $proxy_user on 127.0.0.1:$proxy_port and exited cleanly on stdin EOF"

# 3. Cross-UID disposable git checkout via --prepare + native git status/rev-parse.
[[ -d "$work_base" && -w "$work_base" ]] || fail "work-base: $work_base missing or unwritable"
seed_repo="$tmp_dir/seed"
git init -q -b main "$seed_repo"
git -C "$seed_repo" config user.email "smoke@example.invalid"
git -C "$seed_repo" config user.name "Smoke Test"
printf 'hello\n' >"$seed_repo/file.txt"
git -C "$seed_repo" add file.txt
git -C "$seed_repo" commit -q -m "smoke base"
head_sha=$(git -C "$seed_repo" rev-parse HEAD)
git -C "$seed_repo" update-ref refs/pr-review/bases/1 "$head_sha"
git -C "$seed_repo" update-ref refs/pr-review/heads/1 "$head_sha"

item_dir=$(mktemp -d "$work_base/sandbox.smoke.XXXXXXXX")
chgrp "$sandbox_user" "$item_dir"
chmod 0770 "$item_dir"
bundle_path="$item_dir/pr.bundle"
git -C "$seed_repo" bundle create "$bundle_path" refs/pr-review/bases/1 refs/pr-review/heads/1 >/dev/null 2>&1
chgrp "$sandbox_user" "$bundle_path"
chmod 0640 "$bundle_path"

"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
    --prepare "$item_dir" --bundle "$bundle_path" --number 1 --head "$head_sha"
rm -f -- "$bundle_path"

actual_sha=$("$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
    --chdir "$item_dir/repo" \
    --env "PATH=$PATH" \
    --env "HOME=$item_dir/home" \
    --env "TMPDIR=$item_dir/tmp" \
    --env "LC_ALL=C" -- \
    git rev-parse HEAD)
[[ "$actual_sha" == "$head_sha" ]] || fail "git: expected $head_sha, got $actual_sha"
ok "git       cross-UID checkout owned by $sandbox_user passed git rev-parse HEAD"

# 4. Credential isolation check.
for secret_path in "$HOME/.config/gh/hosts.yml" "$HOME/.config/pr-review/provider.env" "$proxy_secret_file"; do
    if "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
        --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
        test -r "$secret_path" 2>/dev/null; then
        fail "isolation: $sandbox_user can read $secret_path"
    fi
done
ok "isolation $sandbox_user cannot read gh config, provider.env, or proxy secrets"

# 5. Direct non-loopback egress probe.
if (( skip_egress_probe == 0 )); then
    if "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
        --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
        python3 -c 'import socket; s = socket.create_connection(("1.1.1.1", 443), timeout=2); s.close()' >/dev/null 2>&1; then
        fail "egress: $sandbox_user reached 1.1.1.1:443 directly"
    fi
    ok "egress    direct non-loopback connection from $sandbox_user blocked"
fi

# 6. Process teardown + restrictive-file cleanup.
"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
    --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
    bash -c 'mkdir -p locked && printf x > locked/f && chmod 0000 locked/f locked && sleep 60 </dev/null >/dev/null 2>&1 &'

pkill_rc=0
"$sudo_bin" -n /usr/bin/pkill -9 -u "$sandbox_user" >/dev/null 2>&1 || pkill_rc=$?
(( pkill_rc == 0 || pkill_rc == 1 )) || fail "teardown: pkill exited $pkill_rc"
if command -v pgrep >/dev/null 2>&1; then
    for _ in $(seq 1 20); do
        pgrep -u "$sandbox_user" >/dev/null 2>&1 || break
        sleep 0.1
    done
    if pgrep -u "$sandbox_user" >/dev/null 2>&1; then
        fail "teardown: processes owned by $sandbox_user survived pkill -9"
    fi
fi

"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" --cleanup "$item_dir"
rm -rf -- "$item_dir"
[[ ! -e "$item_dir" ]] || fail "cleanup: $item_dir still exists after cleanup"
item_dir=""
ok "teardown  orphan killed and mode-0000 sandbox directory removed cleanly"

printf 'smoke-sandbox-3uid.sh: all three-UID boundary checks passed\n'
