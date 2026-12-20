#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'usage: %s --bot-user USER [--sandbox-user USER] [--proxy-user USER] [--repo-dir PATH] [--dry-run] [--check]\n' "$0" >&2
}

validate_user() {
    local flag="$1" value="$2"
    if [[ ! "$value" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        printf 'setup-sandbox.sh: invalid %s: %s\n' "$flag" "$value" >&2
        exit 2
    fi
}

validate_repo_dir() {
    local value="$1"
    if [[ ! "$value" =~ ^/[A-Za-z0-9._/-]+$ || "$value" == *".."* ]]; then
        printf 'setup-sandbox.sh: --repo-dir must be a safe absolute path without "..": %s\n' "$value" >&2
        exit 2
    fi
}

bot_user=""
sandbox_user="pr-review-sandbox"
proxy_user="pr-review-proxy"
repo_dir=""
dry_run=0
check_only=0

while (($# > 0)); do
    case "$1" in
        --bot-user)
            (($# >= 2)) || { usage; exit 2; }
            bot_user="$2"
            shift 2
            ;;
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
        --repo-dir)
            (($# >= 2)) || { usage; exit 2; }
            repo_dir="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --check)
            check_only=1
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

validate_user --sandbox-user "$sandbox_user"
validate_user --proxy-user "$proxy_user"
if [[ -n "$bot_user" ]]; then
    validate_user --bot-user "$bot_user"
elif (( check_only == 0 )); then
    printf 'setup-sandbox.sh: --bot-user is required\n' >&2
    exit 2
fi

if [[ -z "$repo_dir" ]]; then
    if [[ -n "$bot_user" ]]; then
        repo_dir="/home/$bot_user/projects/repos/pr-review"
    else
        repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
    fi
fi
validate_repo_dir "$repo_dir"

sudoers_file="${PR_REVIEW_SANDBOX_SUDOERS_FILE:-/etc/sudoers.d/pr-review-sandbox}"
nft_dir="${PR_REVIEW_SANDBOX_NFT_DIR:-/etc/nftables.d}"
nft_file="$nft_dir/pr-review-sandbox.nft"
nft_conf="${PR_REVIEW_SANDBOX_NFT_CONF:-/etc/nftables.conf}"
sandbox_work_base="${PR_REVIEW_SANDBOX_WORK_BASE:-/var/tmp/pr-review-sandbox}"

render_sudoers() {
    cat <<EOF
# Managed by pr-review scripts/setup-sandbox.sh
Defaults:$bot_user !requiretty
$bot_user ALL=($sandbox_user) NOPASSWD: $repo_dir/bin/pr-review-sandbox-run
$bot_user ALL=($proxy_user) NOPASSWD: $repo_dir/bin/pr-review-proxy
$bot_user ALL=(root) NOPASSWD: /usr/bin/pkill -9 -u $sandbox_user
EOF
}

render_nft_ruleset() {
    local uid="$1"
    cat <<EOF
table inet pr_review_sandbox {
    chain output {
        type filter hook output priority 0; policy accept;
        meta skuid $uid oifname "lo" accept
        meta skuid $uid ip daddr 127.0.0.0/8 accept
        meta skuid $uid ip6 daddr ::1 accept
        meta skuid $uid drop
    }
}
EOF
}

check_firewall_active() {
    local uid="$1" nft_out="" ipt_out=""
    if command -v nft >/dev/null 2>&1; then
        if nft_out=$(nft list table inet pr_review_sandbox 2>/dev/null); then
            if grep -Eq "meta skuid ($uid|$sandbox_user) .*drop|meta skuid ($uid|$sandbox_user) drop" <<<"$nft_out" &&
                grep -Fq '127.0.0.0/8' <<<"$nft_out" &&
                grep -Fq '::1' <<<"$nft_out"; then
                printf 'nftables table inet pr_review_sandbox active for uid %s\n' "$uid"
                return 0
            fi
        fi
    fi
    if command -v iptables >/dev/null 2>&1; then
        if ipt_out=$(iptables -S OUTPUT 2>/dev/null); then
            if grep -Eq -- "--uid-owner ($uid|$sandbox_user) .*-j DROP" <<<"$ipt_out"; then
                printf 'iptables OUTPUT owner rule active for uid %s\n' "$uid"
                return 0
            fi
        fi
    fi
    return 1
}

run_check() {
    local failures=0 sandbox_uid="" proxy_uid="" mode="" fw_desc=""

    if sandbox_uid=$(id -u "$sandbox_user" 2>/dev/null); then
        printf 'OK   user      sandbox user %s exists (uid %s)\n' "$sandbox_user" "$sandbox_uid"
    else
        printf 'FAIL user      sandbox user %s does not exist\n' "$sandbox_user"
        failures=$((failures + 1))
    fi

    if proxy_uid=$(id -u "$proxy_user" 2>/dev/null); then
        printf 'OK   user      proxy user %s exists (uid %s)\n' "$proxy_user" "$proxy_uid"
    else
        printf 'FAIL user      proxy user %s does not exist\n' "$proxy_user"
        failures=$((failures + 1))
    fi

    if [[ ! -f "$sudoers_file" ]]; then
        printf 'FAIL sudoers   missing %s\n' "$sudoers_file"
        failures=$((failures + 1))
    else
        mode=$(stat -c %a -- "$sudoers_file" 2>/dev/null || printf 'unknown')
        if [[ "$mode" == "440" || "$mode" == "0440" ]]; then
            printf 'OK   sudoers   %s exists with mode %s\n' "$sudoers_file" "$mode"
        else
            printf 'FAIL sudoers   %s has mode %s (expected 440)\n' "$sudoers_file" "$mode"
            failures=$((failures + 1))
        fi
    fi

    if [[ -n "$sandbox_uid" ]] && fw_desc=$(check_firewall_active "$sandbox_uid"); then
        printf 'OK   firewall  %s\n' "$fw_desc"
    else
        printf 'FAIL firewall  no active loopback-only UID egress rule found for %s\n' "$sandbox_user"
        failures=$((failures + 1))
    fi

    (( failures == 0 ))
}

if (( check_only == 1 )); then
    run_check
    exit $?
fi

if (( dry_run == 1 )); then
    preview_uid=$(id -u "$sandbox_user" 2>/dev/null || printf '<sandbox-uid>')
    printf '# Dry-run plan for pr-review three-UID sandbox\n'
    printf 'useradd --system --shell /usr/sbin/nologin --create-home %s\n' "$sandbox_user"
    printf 'useradd --system --shell /usr/sbin/nologin --create-home %s\n' "$proxy_user"
    printf 'usermod -aG %s %s\n' "$sandbox_user" "$bot_user"
    printf 'install -d -o %s -g %s -m 0750 %s\n' "$bot_user" "$sandbox_user" "$sandbox_work_base"
    printf '\n# %s (mode 0440, validated with visudo -cf)\n' "$sudoers_file"
    render_sudoers
    printf '\n# %s (nftables loopback-only egress for uid %s)\n' "$nft_file" "$preview_uid"
    render_nft_ruleset "$preview_uid"
    exit 0
fi

if [[ "$(id -u)" -ne 0 ]]; then
    printf 'setup-sandbox.sh: must run as root to provision users, sudoers, and firewall (use --dry-run or --check)\n' >&2
    exit 1
fi

if ! id -u "$bot_user" >/dev/null 2>&1; then
    printf 'setup-sandbox.sh: bot user %s does not exist\n' "$bot_user" >&2
    exit 1
fi

for sys_user in "$sandbox_user" "$proxy_user"; do
    if ! id -u "$sys_user" >/dev/null 2>&1; then
        useradd --system --shell /usr/sbin/nologin --create-home "$sys_user"
    fi
done

usermod -aG "$sandbox_user" "$bot_user"
install -d -o "$bot_user" -g "$sandbox_user" -m 0750 "$sandbox_work_base"

tmp_sudoers=$(mktemp "${sudoers_file}.tmp.XXXXXXXX")
trap 'rm -f -- "$tmp_sudoers"' EXIT
render_sudoers >"$tmp_sudoers"
chmod 0440 "$tmp_sudoers"
if ! visudo -cf "$tmp_sudoers" >/dev/null; then
    printf 'setup-sandbox.sh: visudo rejected generated sudoers file\n' >&2
    exit 1
fi
mv -f -- "$tmp_sudoers" "$sudoers_file"

sandbox_uid=$(id -u "$sandbox_user")

if command -v nft >/dev/null 2>&1; then
    mkdir -p -- "$nft_dir"
    render_nft_ruleset "$sandbox_uid" >"$nft_file"
    chmod 0644 "$nft_file"
    if [[ -f "$nft_conf" ]] && ! grep -Fq "$nft_file" "$nft_conf"; then
        printf '\ninclude "%s"\n' "$nft_file" >>"$nft_conf"
    fi
    nft delete table inet pr_review_sandbox 2>/dev/null || true
    if ! nft -f "$nft_file"; then
        printf 'setup-sandbox.sh: Gate C firewall error: kernel refused nftables UID egress rules for %s (uid %s)\n' \
            "$sandbox_user" "$sandbox_uid" >&2
        exit 1
    fi
elif command -v iptables >/dev/null 2>&1; then
    if ! iptables -C OUTPUT -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP 2>/dev/null; then
        if ! iptables -I OUTPUT 1 -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP; then
            printf 'setup-sandbox.sh: Gate C firewall error: kernel refused iptables UID egress rule for %s (uid %s)\n' \
                "$sandbox_user" "$sandbox_uid" >&2
            exit 1
        fi
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        if ! ip6tables -C OUTPUT -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP 2>/dev/null; then
            if ! ip6tables -I OUTPUT 1 -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP; then
                printf 'setup-sandbox.sh: Gate C firewall error: kernel refused ip6tables UID egress rule for %s (uid %s)\n' \
                    "$sandbox_user" "$sandbox_uid" >&2
                exit 1
            fi
        fi
    fi
else
    printf 'setup-sandbox.sh: Gate C firewall error: neither nft nor iptables is installed\n' >&2
    exit 1
fi

printf 'setup-sandbox.sh: provisioned sandbox (%s, uid %s), proxy (%s), sudoers, and loopback-only egress\n' \
    "$sandbox_user" "$sandbox_uid" "$proxy_user"
