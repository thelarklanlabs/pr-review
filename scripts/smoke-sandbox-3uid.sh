#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd -- "$script_dir/.." && pwd)

usage() {
    printf 'usage: %s [--sandbox-user USER] [--proxy-user USER] [--work-base DIR] [--check-bin PATH] [--proxy-secret-file FILE] [--provider-bin PATH] [--egress-ipv4-target HOST:PORT] [--egress-ipv6-target HOST:PORT] [--skip-egress-probe]\n' "$0" >&2
}

sandbox_user="pr-review-sandbox"
proxy_user="pr-review-proxy"
work_base="${PR_REVIEW_SANDBOX_WORK_BASE:-/var/tmp/pr-review-sandbox}"
check_bin="${PR_REVIEW_SANDBOX_CHECK_BIN:-/usr/local/libexec/pr-review-sandbox-check}"
proxy_state_dir="${PR_REVIEW_PROXY_STATE_DIR:-/var/lib/pr-review-proxy}"
proxy_secret_file="${PR_REVIEW_PROXY_SECRET_ENV_FILE:-/etc/pr-review-proxy/secrets.env}"
provider_bin="${PR_REVIEW_PROVIDER_BIN:-}"
sudo_bin="${PR_REVIEW_SUDO_BIN:-sudo}"
egress_ipv4_target="1.1.1.1:443"
egress_ipv6_target="[2606:4700:4700::1111]:443"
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
        --provider-bin)
            (($# >= 2)) || { usage; exit 2; }
            provider_bin="$2"
            shift 2
            ;;
        --egress-ipv4-target)
            (($# >= 2)) || { usage; exit 2; }
            egress_ipv4_target="$2"
            shift 2
            ;;
        --egress-ipv6-target)
            (($# >= 2)) || { usage; exit 2; }
            egress_ipv6_target="$2"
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
ctrl_pid=""

cleanup() {
    if [[ -n "$ctrl_pid" ]]; then
        kill "$ctrl_pid" 2>/dev/null || true
        wait "$ctrl_pid" 2>/dev/null || true
        ctrl_pid=""
    fi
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

bot_name=$(id -un)
bot_uid=$(id -u)
[[ "$bot_uid" != "0" ]] || fail "identity: run smoke-sandbox-3uid.sh as the non-root bot user"
sandbox_uid=$(id -u "$sandbox_user" 2>/dev/null) || fail "identity: missing sandbox user $sandbox_user"
proxy_uid=$(id -u "$proxy_user" 2>/dev/null) || fail "identity: missing proxy user $proxy_user"
if [[ "$sandbox_uid" == "0" || "$proxy_uid" == "0" ||
    "$bot_uid" == "$sandbox_uid" || "$bot_uid" == "$proxy_uid" || "$sandbox_uid" == "$proxy_uid" ]]; then
    fail "identity: bot ($bot_uid), sandbox ($sandbox_uid), and proxy ($proxy_uid) must be distinct nonzero UIDs"
fi

# 1. Root-owned sandbox verifier via sudo -n with runtime identity binding.
if ! verify_out=$("$sudo_bin" -n "$check_bin" 2>&1); then
    fail "verifier: $check_bin failed: $verify_out"
fi
id_line=$(grep -E '^OK[[:space:]]+identity[[:space:]]+' <<<"$verify_out" | head -n 1 || true)
if [[ -z "$id_line" ]] ||
    ! grep -Eq "(^|[[:space:]])bot=${bot_name}:${bot_uid}([[:space:]]|$)" <<<"$id_line" ||
    ! grep -Eq "(^|[[:space:]])sandbox=${sandbox_user}:${sandbox_uid}([[:space:]]|$)" <<<"$id_line" ||
    ! grep -Eq "(^|[[:space:]])proxy=${proxy_user}:${proxy_uid}([[:space:]]|$)" <<<"$id_line"; then
    fail "verifier: identity mismatch (got: ${id_line:-missing})"
fi
ok "verifier  root verifier passed via sudo -n (bot=${bot_name}:${bot_uid} sandbox=${sandbox_user}:${sandbox_uid} proxy=${proxy_user}:${proxy_uid})"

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

ensure_sandbox_group() {
    local target="$1" current_grp=""
    current_grp=$(stat -c %G -- "$target" 2>/dev/null || true)
    if [[ "$current_grp" == "$sandbox_user" ]]; then
        return 0
    fi
    if ! chgrp "$sandbox_user" "$target" 2>/dev/null; then
        fail "group: cannot chgrp $target to $sandbox_user (start a new login session, run via 'sg $sandbox_user -c ...', or re-run sudo scripts/setup-sandbox.sh so $work_base has setgid mode 2750)"
    fi
}

item_dir=$(mktemp -d "$work_base/sandbox.smoke.XXXXXXXX")
ensure_sandbox_group "$item_dir"
chmod 2770 "$item_dir"
bundle_path="$item_dir/pr.bundle"
git -C "$seed_repo" bundle create "$bundle_path" refs/pr-review/bases/1 refs/pr-review/heads/1 >/dev/null 2>&1
ensure_sandbox_group "$bundle_path"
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

if [[ -n "$provider_bin" ]]; then
    if ! "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
        --chdir "$item_dir/repo" \
        --env "PATH=$PATH" \
        --env "HOME=$item_dir/home" \
        --env "TMPDIR=$item_dir/tmp" \
        --env "LC_ALL=C" -- \
        "$provider_bin" --version >/dev/null 2>&1; then
        fail "provider: $sandbox_user cannot execute $provider_bin --version (ensure parent directories are traversable by $sandbox_user or install CLI in /usr/local/bin)"
    fi
    ok "provider  $sandbox_user executed $provider_bin --version"
fi

# 4. Credential isolation check.
for secret_path in "$HOME/.config/gh/hosts.yml" "$HOME/.config/pr-review/provider.env" "$proxy_secret_file"; do
    if "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
        --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
        test -r "$secret_path" 2>/dev/null; then
        fail "isolation: $sandbox_user can read $secret_path"
    fi
done
ok "isolation $sandbox_user cannot read gh config, provider.env, or proxy secrets"

# 5. Positive loopback control + dual-stack external egress containment probe.
probe_target_py='
import socket, sys
family = socket.AF_INET6 if sys.argv[1] == "ipv6" else socket.AF_INET
host = sys.argv[2]
port = int(sys.argv[3])
s = socket.socket(family, socket.SOCK_STREAM)
s.settimeout(2.0)
try:
    s.connect((host, port))
except OSError:
    sys.exit(10)
finally:
    s.close()
sys.exit(0)
'

parse_host_port() {
    python3 - "$1" <<'PY'
import sys
raw = sys.argv[1]
if raw.startswith("["):
    host, rest = raw[1:].split("]:", 1)
    port = int(rest)
else:
    host, port_s = raw.rsplit(":", 1)
    port = int(port_s)
print(host)
print(port)
PY
}

# Positive loopback control: sandbox MUST be able to reach 127.0.0.1.
ctrl_ready="$tmp_dir/ctrl.ready"
python3 - "$ctrl_ready" <<'PY' &
import socket, sys
from pathlib import Path
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
s.listen(5)
Path(sys.argv[1]).write_text(f"{s.getsockname()[1]}\n", encoding="utf-8")
while True:
    conn, _ = s.accept()
    conn.close()
PY
ctrl_pid=$!
for _ in $(seq 1 100); do [[ -s "$ctrl_ready" ]] && break; sleep 0.05; done
[[ -s "$ctrl_ready" ]] || fail "egress: local loopback control listener failed to start"
ctrl_port=$(<"$ctrl_ready")

lo_rc=0
"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
    --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
    python3 -c "$probe_target_py" ipv4 127.0.0.1 "$ctrl_port" >/dev/null 2>&1 || lo_rc=$?
kill "$ctrl_pid" 2>/dev/null || true
wait "$ctrl_pid" 2>/dev/null || true
ctrl_pid=""
[[ "$lo_rc" == "0" ]] || fail "egress: sandbox failed positive loopback control probe (exit $lo_rc)"

if (( skip_egress_probe == 0 )); then
    mapfile -t v4_parts < <(parse_host_port "$egress_ipv4_target")
    v4_host="${v4_parts[0]}"
    v4_port="${v4_parts[1]}"

    bot_v4_rc=0
    python3 -c "$probe_target_py" ipv4 "$v4_host" "$v4_port" >/dev/null 2>&1 || bot_v4_rc=$?
    [[ "$bot_v4_rc" == "0" ]] || fail "egress: IPv4 control endpoint $egress_ipv4_target is unreachable from bot user (exit $bot_v4_rc)"

    sb_v4_rc=0
    "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
        --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
        python3 -c "$probe_target_py" ipv4 "$v4_host" "$v4_port" >/dev/null 2>&1 || sb_v4_rc=$?
    if [[ "$sb_v4_rc" == "0" ]]; then
        fail "egress: $sandbox_user reached IPv4 $egress_ipv4_target directly"
    elif [[ "$sb_v4_rc" != "10" ]]; then
        fail "egress: IPv4 sandbox probe failed unexpectedly (exit $sb_v4_rc instead of 10)"
    fi

    v6_checked="skipped (no IPv6 default route)"
    if [[ -f /proc/net/if_inet6 ]] && command -v ip >/dev/null 2>&1 && [[ -n "$(ip -6 route show default 2>/dev/null || true)" ]]; then
        mapfile -t v6_parts < <(parse_host_port "$egress_ipv6_target")
        v6_host="${v6_parts[0]}"
        v6_port="${v6_parts[1]}"

        bot_v6_rc=0
        python3 -c "$probe_target_py" ipv6 "$v6_host" "$v6_port" >/dev/null 2>&1 || bot_v6_rc=$?
        [[ "$bot_v6_rc" == "0" ]] || fail "egress: IPv6 control endpoint $egress_ipv6_target is unreachable from bot user (exit $bot_v6_rc)"

        sb_v6_rc=0
        "$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
            --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
            python3 -c "$probe_target_py" ipv6 "$v6_host" "$v6_port" >/dev/null 2>&1 || sb_v6_rc=$?
        if [[ "$sb_v6_rc" == "0" ]]; then
            fail "egress: $sandbox_user reached IPv6 $egress_ipv6_target directly"
        elif [[ "$sb_v6_rc" != "10" ]]; then
            fail "egress: IPv6 sandbox probe failed unexpectedly (exit $sb_v6_rc instead of 10)"
        fi
        v6_checked="blocked ($egress_ipv6_target)"
    fi
    ok "egress    loopback ok; IPv4 blocked ($egress_ipv4_target); IPv6 $v6_checked"
else
    ok "egress    loopback ok (external probe skipped)"
fi

# 6. Synchronized orphan startup + verified process teardown + mode-0000 cleanup.
orphan_pid_file="$item_dir/orphan.pid"
: >"$orphan_pid_file"
ensure_sandbox_group "$orphan_pid_file"
chmod 0660 "$orphan_pid_file"
# shellcheck disable=SC2016
"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" \
    --chdir "$item_dir/tmp" --env "PATH=$PATH" --env "HOME=$item_dir/home" --env "TMPDIR=$item_dir/tmp" -- \
    bash -c '
        set -euo pipefail
        mkdir -p locked && printf x > locked/f && chmod 0000 locked/f locked
        sleep 60 </dev/null >/dev/null 2>&1 &
        pid=$!
        kill -0 "$pid"
        printf "%s\n" "$pid" > "$1"
    ' _ "$orphan_pid_file"

orphan_pid=$(<"$orphan_pid_file")
[[ "$orphan_pid" =~ ^[1-9][0-9]*$ ]] || fail "teardown: invalid orphan pid recorded: ${orphan_pid:-empty}"
orphan_uid=$(ps -p "$orphan_pid" -o uid= 2>/dev/null | tr -d '[:space:]' || true)
[[ "$orphan_uid" == "$sandbox_uid" ]] || fail "teardown: expected live orphan pid $orphan_pid owned by uid $sandbox_uid (got uid=${orphan_uid:-dead})"

pkill_rc=0
"$sudo_bin" -n /usr/bin/pkill -9 -u "$sandbox_user" >/dev/null 2>&1 || pkill_rc=$?
(( pkill_rc == 0 || pkill_rc == 1 )) || fail "teardown: pkill exited $pkill_rc"
for _ in $(seq 1 20); do
    if ! ps -p "$orphan_pid" >/dev/null 2>&1 && ! pgrep -u "$sandbox_user" >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done
if ps -p "$orphan_pid" >/dev/null 2>&1 || pgrep -u "$sandbox_user" >/dev/null 2>&1; then
    fail "teardown: orphan pid $orphan_pid or another $sandbox_user process survived pkill -9"
fi
rm -f -- "$orphan_pid_file"

"$sudo_bin" -n -u "$sandbox_user" -- "$repo_dir/bin/pr-review-sandbox-run" --cleanup "$item_dir"
rm -rf -- "$item_dir"
[[ ! -e "$item_dir" ]] || fail "cleanup: $item_dir still exists after cleanup"
item_dir=""
ok "teardown  verified live orphan killed and mode-0000 sandbox directory removed cleanly"

printf 'smoke-sandbox-3uid.sh: all three-UID boundary checks passed\n'
