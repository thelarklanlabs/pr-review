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
    if [[ "$value" == "root" ]]; then
        printf 'setup-sandbox.sh: %s must not be root\n' "$flag" >&2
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

if [[ "$sandbox_user" == "$proxy_user" ]]; then
    printf 'setup-sandbox.sh: --sandbox-user and --proxy-user must be distinct\n' >&2
    exit 2
fi
if [[ -n "$bot_user" && ( "$bot_user" == "$sandbox_user" || "$bot_user" == "$proxy_user" ) ]]; then
    printf 'setup-sandbox.sh: --bot-user, --sandbox-user, and --proxy-user must be three distinct users\n' >&2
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
proxy_state_dir="${PR_REVIEW_PROXY_STATE_DIR:-/var/lib/pr-review-proxy}"
proxy_secret_dir="${PR_REVIEW_PROXY_SECRET_DIR:-/etc/pr-review-proxy}"
sandbox_conf="${PR_REVIEW_SANDBOX_CONF_FILE:-/etc/pr-review-sandbox.conf}"
sandbox_check_bin="${PR_REVIEW_SANDBOX_CHECK_BIN:-/usr/local/libexec/pr-review-sandbox-check}"
ipv6_proc="${PR_REVIEW_SANDBOX_IPV6_PROC:-/proc/net/if_inet6}"

render_sudoers() {
    cat <<EOF
# Managed by pr-review scripts/setup-sandbox.sh
Defaults:$bot_user !requiretty, !use_pty
$bot_user ALL=($sandbox_user) NOPASSWD: $repo_dir/bin/pr-review-sandbox-run
$bot_user ALL=($proxy_user) NOPASSWD: $repo_dir/bin/pr-review-proxy
$bot_user ALL=(root) NOPASSWD: /usr/bin/pkill -9 -u $sandbox_user
$bot_user ALL=(root) NOPASSWD: $sandbox_check_bin ""
EOF
}

render_nft_ruleset() {
    local uid="$1"
    cat <<EOF
table inet pr_review_sandbox
flush table inet pr_review_sandbox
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

render_sandbox_conf() {
    cat <<EOF
BOT_USER=$bot_user
SANDBOX_USER=$sandbox_user
PROXY_USER=$proxy_user
SUDOERS_FILE=$sudoers_file
WORK_BASE=$sandbox_work_base
PROXY_STATE_DIR=$proxy_state_dir
PROXY_SECRET_DIR=$proxy_secret_dir
IPV6_PROC=$ipv6_proc
EOF
}

verify_nft_ruleset_text() {
    local uid="$1" user="$2" text="$3"
    awk -v uid="$uid" -v user="$user" '
        function trim(s) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            gsub(/[[:space:]]+/, " ", s)
            return s
        }
        function is_exact_lo_accept(line, pat) {
            pat = "^meta skuid (" uid "|" user ") (oifname \"lo\"|ip daddr 127\\.0\\.0\\.0/8|ip6 daddr ::1) accept$"
            return (line ~ pat)
        }
        function is_exact_drop(line, pat) {
            pat = "^meta skuid (" uid "|" user ")( oifname != \"lo\")? drop$"
            return (line ~ pat)
        }
        BEGIN {
            in_table = 0; in_chain = 0; depth = 0
            has_hook = 0; seen_drop = 0; bad_rule = 0
            has_v4_lo = 0; has_v6_lo = 0; ok = 0
        }
        {
            line = $0
            sub(/#.*/, "", line)
            line = trim(line)
            if (line == "") next
            if (line ~ /^table inet pr_review_sandbox \{$/) {
                in_table = 1; depth = 1; next
            }
            if (!in_table) next
            if (line ~ /^chain [A-Za-z0-9_-]+ \{$/) {
                in_chain = 1; depth++
                has_hook = 0; seen_drop = 0; bad_rule = 0; has_v4_lo = 0; has_v6_lo = 0
                next
            }
            if (line == "}") {
                if (in_chain) {
                    if (has_hook && seen_drop && !bad_rule && has_v4_lo && has_v6_lo) {
                        ok = 1
                    }
                    in_chain = 0
                }
                depth--
                if (depth <= 0) in_table = 0
                next
            }
            if (!in_chain) next
            if (line ~ /^type filter hook output priority -?[0-9]+; policy (accept|drop);$/) {
                has_hook = 1
                next
            }
            if (seen_drop) next
            if (is_exact_drop(line)) {
                if (line ~ /oifname != "lo"/) {
                    has_v4_lo = 1; has_v6_lo = 1
                }
                seen_drop = 1
            } else if (is_exact_lo_accept(line)) {
                if (line ~ /oifname "lo"/) { has_v4_lo = 1; has_v6_lo = 1 }
                if (line ~ /127\.0\.0\.0\/8/) has_v4_lo = 1
                if (line ~ /::1/) has_v6_lo = 1
            } else {
                bad_rule = 1
            }
        }
        END { exit(ok ? 0 : 1) }
    ' <<<"$text"
}

verify_iptables_output_text() {
    local uid="$1" user="$2" text="$3"
    awk -v uid="$uid" -v user="$user" '
        function trim(s) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            gsub(/[[:space:]]+/, " ", s)
            return s
        }
        BEGIN { seen_drop = 0; bad_rule = 0 }
        {
            line = trim($0)
            if (line !~ /^-A OUTPUT /) next
            if (seen_drop) next
            if (line ~ ("^-A OUTPUT ! -o lo -m owner --uid-owner (" uid "|" user ") -j DROP$") ||
                line ~ ("^-A OUTPUT -m owner --uid-owner (" uid "|" user ") ! -o lo -j DROP$")) {
                seen_drop = 1
                next
            }
            # Allow earlier rules only if strictly loopback-only or explicitly scoped to another UID.
            if (line ~ /(^| )-o lo( |$)/ && line !~ /! -o lo/) {
                next
            }
            if (line ~ /--uid-owner / && line !~ ("--uid-owner (" uid "|" user ")( |$)")) {
                next
            }
            bad_rule = 1
        }
        END { exit((seen_drop && !bad_rule) ? 0 : 1) }
    ' <<<"$text"
}

is_perm_error() {
    grep -Eiq 'Operation not permitted|Permission denied|must be root|EPERM' <<<"$1"
}

check_firewall_active() {
    local uid="$1" user="$2" nft_out="" nft_err="" ipt_out="" ipt_err="" ip6_out="" ip6_err=""
    local perm_denied=0 nft_rc=0 ipt_rc=0 ip6_rc=0
    local err_tmp
    err_tmp=$(mktemp)

    if command -v nft >/dev/null 2>&1; then
        nft_out=$(nft list table inet pr_review_sandbox 2>"$err_tmp") || nft_rc=$?
        nft_err=$(<"$err_tmp")
        if (( nft_rc == 0 )); then
            if verify_nft_ruleset_text "$uid" "$user" "$nft_out"; then
                rm -f -- "$err_tmp"
                printf 'nftables table inet pr_review_sandbox active for uid %s\n' "$uid"
                return 0
            fi
        elif is_perm_error "$nft_err"; then
            perm_denied=1
        fi
    fi

    if command -v iptables >/dev/null 2>&1; then
        ipt_out=$(iptables -S OUTPUT 2>"$err_tmp") || ipt_rc=$?
        ipt_err=$(<"$err_tmp")
        if (( ipt_rc == 0 )); then
            if verify_iptables_output_text "$uid" "$user" "$ipt_out"; then
                if [[ -f "$ipv6_proc" ]]; then
                    if command -v ip6tables >/dev/null 2>&1; then
                        ip6_out=$(ip6tables -S OUTPUT 2>"$err_tmp") || ip6_rc=$?
                        ip6_err=$(<"$err_tmp")
                        if (( ip6_rc == 0 )) && verify_iptables_output_text "$uid" "$user" "$ip6_out"; then
                            rm -f -- "$err_tmp"
                            printf 'iptables + ip6tables OUTPUT owner rules active for uid %s\n' "$uid"
                            return 0
                        elif (( ip6_rc != 0 )) && is_perm_error "$ip6_err"; then
                            perm_denied=1
                        fi
                    fi
                else
                    rm -f -- "$err_tmp"
                    printf 'iptables OUTPUT owner rule active for uid %s (IPv6 disabled)\n' "$uid"
                    return 0
                fi
            fi
        elif is_perm_error "$ipt_err"; then
            perm_denied=1
        fi
    fi

    rm -f -- "$err_tmp"
    if (( perm_denied == 1 )); then
        return 3
    fi
    return 1
}

render_sandbox_check_script() {
    cat <<'SCRIPT_HEAD'
#!/usr/bin/env bash
set -euo pipefail

if (($# > 0)); then
    printf 'pr-review-sandbox-check: unexpected arguments\n' >&2
    exit 2
fi
SCRIPT_HEAD
    printf 'conf_file=%q\n' "$sandbox_conf"
    cat <<'SCRIPT_BODY'
if [[ ! -f "$conf_file" || -L "$conf_file" ]]; then
    printf 'FAIL config    missing %s\n' "$conf_file"
    exit 1
fi
conf_perm=$(stat -c %a -- "$conf_file" 2>/dev/null || printf 'unknown')
if [[ "$conf_perm" != "644" && "$conf_perm" != "0644" && "$conf_perm" != "600" && "$conf_perm" != "0600" && "$conf_perm" != "444" && "$conf_perm" != "0444" ]]; then
    printf 'FAIL config    %s has unexpected mode %s\n' "$conf_file" "$conf_perm"
    exit 1
fi

BOT_USER=""
SANDBOX_USER=""
PROXY_USER=""
SUDOERS_FILE=""
WORK_BASE=""
PROXY_STATE_DIR=""
PROXY_SECRET_DIR=""
IPV6_PROC="/proc/net/if_inet6"

while IFS='=' read -r k v; do
    case "$k" in
        BOT_USER) BOT_USER="$v" ;;
        SANDBOX_USER) SANDBOX_USER="$v" ;;
        PROXY_USER) PROXY_USER="$v" ;;
        SUDOERS_FILE) SUDOERS_FILE="$v" ;;
        WORK_BASE) WORK_BASE="$v" ;;
        PROXY_STATE_DIR) PROXY_STATE_DIR="$v" ;;
        PROXY_SECRET_DIR) PROXY_SECRET_DIR="$v" ;;
        IPV6_PROC) IPV6_PROC="$v" ;;
    esac
done <"$conf_file"

verify_nft_ruleset_text() {
    local uid="$1" user="$2" text="$3"
    awk -v uid="$uid" -v user="$user" '
        function trim(s) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            gsub(/[[:space:]]+/, " ", s)
            return s
        }
        function is_exact_lo_accept(line, pat) {
            pat = "^meta skuid (" uid "|" user ") (oifname \"lo\"|ip daddr 127\\.0\\.0\\.0/8|ip6 daddr ::1) accept$"
            return (line ~ pat)
        }
        function is_exact_drop(line, pat) {
            pat = "^meta skuid (" uid "|" user ")( oifname != \"lo\")? drop$"
            return (line ~ pat)
        }
        BEGIN {
            in_table = 0; in_chain = 0; depth = 0
            has_hook = 0; seen_drop = 0; bad_rule = 0
            has_v4_lo = 0; has_v6_lo = 0; ok = 0
        }
        {
            line = $0
            sub(/#.*/, "", line)
            line = trim(line)
            if (line == "") next
            if (line ~ /^table inet pr_review_sandbox \{$/) {
                in_table = 1; depth = 1; next
            }
            if (!in_table) next
            if (line ~ /^chain [A-Za-z0-9_-]+ \{$/) {
                in_chain = 1; depth++
                has_hook = 0; seen_drop = 0; bad_rule = 0; has_v4_lo = 0; has_v6_lo = 0
                next
            }
            if (line == "}") {
                if (in_chain) {
                    if (has_hook && seen_drop && !bad_rule && has_v4_lo && has_v6_lo) {
                        ok = 1
                    }
                    in_chain = 0
                }
                depth--
                if (depth <= 0) in_table = 0
                next
            }
            if (!in_chain) next
            if (line ~ /^type filter hook output priority -?[0-9]+; policy (accept|drop);$/) {
                has_hook = 1
                next
            }
            if (seen_drop) next
            if (is_exact_drop(line)) {
                if (line ~ /oifname != "lo"/) {
                    has_v4_lo = 1; has_v6_lo = 1
                }
                seen_drop = 1
            } else if (is_exact_lo_accept(line)) {
                if (line ~ /oifname "lo"/) { has_v4_lo = 1; has_v6_lo = 1 }
                if (line ~ /127\.0\.0\.0\/8/) has_v4_lo = 1
                if (line ~ /::1/) has_v6_lo = 1
            } else {
                bad_rule = 1
            }
        }
        END { exit(ok ? 0 : 1) }
    ' <<<"$text"
}

verify_iptables_output_text() {
    local uid="$1" user="$2" text="$3"
    awk -v uid="$uid" -v user="$user" '
        function trim(s) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
            gsub(/[[:space:]]+/, " ", s)
            return s
        }
        BEGIN { seen_drop = 0; bad_rule = 0 }
        {
            line = trim($0)
            if (line !~ /^-A OUTPUT /) next
            if (seen_drop) next
            if (line ~ ("^-A OUTPUT ! -o lo -m owner --uid-owner (" uid "|" user ") -j DROP$") ||
                line ~ ("^-A OUTPUT -m owner --uid-owner (" uid "|" user ") ! -o lo -j DROP$")) {
                seen_drop = 1
                next
            }
            # Allow earlier rules only if strictly loopback-only or explicitly scoped to another UID.
            if (line ~ /(^| )-o lo( |$)/ && line !~ /! -o lo/) {
                next
            }
            if (line ~ /--uid-owner / && line !~ ("--uid-owner (" uid "|" user ")( |$)")) {
                next
            }
            bad_rule = 1
        }
        END { exit((seen_drop && !bad_rule) ? 0 : 1) }
    ' <<<"$text"
}

is_perm_error() {
    grep -Eiq 'Operation not permitted|Permission denied|must be root|EPERM' <<<"$1"
}

failures=0
bot_uid=$(id -u "$BOT_USER" 2>/dev/null || true)
sandbox_uid=$(id -u "$SANDBOX_USER" 2>/dev/null || true)
proxy_uid=$(id -u "$PROXY_USER" 2>/dev/null || true)

if [[ -z "$bot_uid" || "$bot_uid" == "0" || -z "$sandbox_uid" || "$sandbox_uid" == "0" || -z "$proxy_uid" || "$proxy_uid" == "0" ]]; then
    printf 'FAIL user      missing or root UID among bot=%s sandbox=%s proxy=%s\n' "${bot_uid:-missing}" "${sandbox_uid:-missing}" "${proxy_uid:-missing}"
    failures=$((failures + 1))
elif [[ "$bot_uid" == "$sandbox_uid" || "$bot_uid" == "$proxy_uid" || "$sandbox_uid" == "$proxy_uid" ]]; then
    printf 'FAIL user      overlapping UIDs among bot=%s sandbox=%s proxy=%s\n' "$bot_uid" "$sandbox_uid" "$proxy_uid"
    failures=$((failures + 1))
else
    printf 'OK   identity  bot=%s:%s sandbox=%s:%s proxy=%s:%s\n' \
        "$BOT_USER" "$bot_uid" "$SANDBOX_USER" "$sandbox_uid" "$PROXY_USER" "$proxy_uid"
fi

if [[ -n "$bot_uid" && -n "$sandbox_uid" ]]; then
    if id -nG "$BOT_USER" 2>/dev/null | tr ' ' '\n' | grep -Fxq "$SANDBOX_USER"; then
        printf 'OK   group     %s is a member of %s\n' "$BOT_USER" "$SANDBOX_USER"
    else
        printf 'FAIL group     %s is not a member of %s\n' "$BOT_USER" "$SANDBOX_USER"
        failures=$((failures + 1))
    fi
fi

if [[ ! -f "$SUDOERS_FILE" ]]; then
    printf 'FAIL sudoers   missing %s\n' "$SUDOERS_FILE"
    failures=$((failures + 1))
else
    mode=$(stat -c %a -- "$SUDOERS_FILE" 2>/dev/null || printf 'unknown')
    if [[ "$mode" != "440" && "$mode" != "0440" ]]; then
        printf 'FAIL sudoers   %s has mode %s (expected 440)\n' "$SUDOERS_FILE" "$mode"
        failures=$((failures + 1))
    elif command -v visudo >/dev/null 2>&1 && ! visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1; then
        printf 'FAIL sudoers   visudo rejected %s\n' "$SUDOERS_FILE"
        failures=$((failures + 1))
    else
        printf 'OK   sudoers   %s exists with mode %s\n' "$SUDOERS_FILE" "$mode"
    fi
fi

if [[ -d "$WORK_BASE" && -d "$PROXY_STATE_DIR" && -d "$PROXY_SECRET_DIR" ]]; then
    printf 'OK   storage   work=%s proxy_state=%s proxy_secrets=%s\n' "$WORK_BASE" "$PROXY_STATE_DIR" "$PROXY_SECRET_DIR"
else
    printf 'FAIL storage   missing one or more sandbox/proxy directories (%s, %s, %s)\n' "$WORK_BASE" "$PROXY_STATE_DIR" "$PROXY_SECRET_DIR"
    failures=$((failures + 1))
fi

fw_ok=0
fw_perm_denied=0
fw_err_tmp=$(mktemp)
trap 'rm -f -- "$fw_err_tmp"' EXIT
if [[ -n "$sandbox_uid" && "$sandbox_uid" != "0" ]]; then
    if command -v nft >/dev/null 2>&1; then
        nft_rc=0
        nft_out=$(nft list table inet pr_review_sandbox 2>"$fw_err_tmp") || nft_rc=$?
        nft_err=$(<"$fw_err_tmp")
        if (( nft_rc == 0 )); then
            if verify_nft_ruleset_text "$sandbox_uid" "$SANDBOX_USER" "$nft_out"; then
                printf 'OK   firewall  nftables table inet pr_review_sandbox active for uid %s\n' "$sandbox_uid"
                fw_ok=1
            fi
        elif is_perm_error "$nft_err"; then
            fw_perm_denied=1
        fi
    fi
    if (( fw_ok == 0 )) && command -v iptables >/dev/null 2>&1; then
        ipt_rc=0
        ipt_out=$(iptables -S OUTPUT 2>"$fw_err_tmp") || ipt_rc=$?
        ipt_err=$(<"$fw_err_tmp")
        if (( ipt_rc == 0 )) && verify_iptables_output_text "$sandbox_uid" "$SANDBOX_USER" "$ipt_out"; then
            if [[ -f "$IPV6_PROC" ]]; then
                if command -v ip6tables >/dev/null 2>&1; then
                    ip6_rc=0
                    ip6_out=$(ip6tables -S OUTPUT 2>"$fw_err_tmp") || ip6_rc=$?
                    ip6_err=$(<"$fw_err_tmp")
                    if (( ip6_rc == 0 )) && verify_iptables_output_text "$sandbox_uid" "$SANDBOX_USER" "$ip6_out"; then
                        printf 'OK   firewall  iptables + ip6tables OUTPUT owner rules active for uid %s\n' "$sandbox_uid"
                        fw_ok=1
                    elif (( ip6_rc != 0 )) && is_perm_error "$ip6_err"; then
                        fw_perm_denied=1
                    fi
                fi
            else
                printf 'OK   firewall  iptables OUTPUT owner rule active for uid %s (IPv6 disabled)\n' "$sandbox_uid"
                fw_ok=1
            fi
        elif (( ipt_rc != 0 )) && is_perm_error "$ipt_err"; then
            fw_perm_denied=1
        fi
    fi
fi
if (( fw_ok == 0 )); then
    if (( fw_perm_denied == 1 )); then
        printf 'FAIL firewall  permission denied querying firewall rules for %s\n' "$SANDBOX_USER"
    else
        printf 'FAIL firewall  effective dual-stack loopback-only UID egress rule missing for %s\n' "$SANDBOX_USER"
    fi
    failures=$((failures + 1))
fi

(( failures == 0 ))
SCRIPT_BODY
}

run_check() {
    local failures=0 bot_uid="" sandbox_uid="" proxy_uid="" mode="" fw_desc="" fw_rc=0

    if [[ -n "$bot_user" ]]; then
        if bot_uid=$(id -u "$bot_user" 2>/dev/null); then
            if [[ "$bot_uid" == "0" ]]; then
                printf 'FAIL user      bot user %s resolves to uid 0\n' "$bot_user"
                failures=$((failures + 1))
            else
                printf 'OK   user      bot user %s exists (uid %s)\n' "$bot_user" "$bot_uid"
            fi
        else
            printf 'FAIL user      bot user %s does not exist\n' "$bot_user"
            failures=$((failures + 1))
        fi
    fi

    if sandbox_uid=$(id -u "$sandbox_user" 2>/dev/null); then
        if [[ "$sandbox_uid" == "0" ]]; then
            printf 'FAIL user      sandbox user %s resolves to uid 0\n' "$sandbox_user"
            failures=$((failures + 1))
        else
            printf 'OK   user      sandbox user %s exists (uid %s)\n' "$sandbox_user" "$sandbox_uid"
        fi
    else
        printf 'FAIL user      sandbox user %s does not exist\n' "$sandbox_user"
        failures=$((failures + 1))
    fi

    if proxy_uid=$(id -u "$proxy_user" 2>/dev/null); then
        if [[ "$proxy_uid" == "0" ]]; then
            printf 'FAIL user      proxy user %s resolves to uid 0\n' "$proxy_user"
            failures=$((failures + 1))
        else
            printf 'OK   user      proxy user %s exists (uid %s)\n' "$proxy_user" "$proxy_uid"
        fi
    else
        printf 'FAIL user      proxy user %s does not exist\n' "$proxy_user"
        failures=$((failures + 1))
    fi

    if [[ -n "$sandbox_uid" && -n "$proxy_uid" && "$sandbox_uid" == "$proxy_uid" ]]; then
        printf 'FAIL user      sandbox user %s and proxy user %s share uid %s\n' "$sandbox_user" "$proxy_user" "$sandbox_uid"
        failures=$((failures + 1))
    fi
    if [[ -n "$bot_uid" && ( "$bot_uid" == "$sandbox_uid" || "$bot_uid" == "$proxy_uid" ) ]]; then
        printf 'FAIL user      bot user %s overlaps uid %s with sandbox/proxy\n' "$bot_user" "$bot_uid"
        failures=$((failures + 1))
    fi

    local sudoers_parent
    sudoers_parent=$(dirname -- "$sudoers_file")
    if [[ -d "$sudoers_parent" && ! -x "$sudoers_parent" ]]; then
        printf 'FAIL sudoers   permission denied inspecting %s (run as root or via %s)\n' "$sudoers_file" "$sandbox_check_bin"
        failures=$((failures + 1))
    elif [[ ! -f "$sudoers_file" ]]; then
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

    if [[ -n "$sandbox_uid" && "$sandbox_uid" != "0" ]]; then
        set +e
        fw_desc=$(check_firewall_active "$sandbox_uid" "$sandbox_user")
        fw_rc=$?
        set -e
        if (( fw_rc == 0 )); then
            printf 'OK   firewall  %s\n' "$fw_desc"
        elif (( fw_rc == 3 )); then
            printf 'FAIL firewall  permission denied querying firewall rules for %s (run as root or via %s)\n' \
                "$sandbox_user" "$sandbox_check_bin"
            failures=$((failures + 1))
        else
            printf 'FAIL firewall  no effective dual-stack loopback-only UID egress rule found for %s\n' "$sandbox_user"
            failures=$((failures + 1))
        fi
    else
        printf 'FAIL firewall  cannot verify egress rules without a valid nonzero uid for %s\n' "$sandbox_user"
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
    printf 'install -d -o %s -g %s -m 0700 %s %s/cache\n' "$proxy_user" "$proxy_user" "$proxy_state_dir" "$proxy_state_dir"
    printf 'install -d -o %s -g %s -m 0700 %s\n' "$proxy_user" "$proxy_user" "$proxy_secret_dir"
    printf '\n# %s (mode 0644, root:root)\n' "$sandbox_conf"
    render_sandbox_conf
    printf '\n# %s (mode 0755, root:root read-only verifier)\n' "$sandbox_check_bin"
    printf '\n# %s (mode 0440, validated with visudo -cf)\n' "$sudoers_file"
    render_sudoers
    printf '\n# %s (atomic nftables loopback-only egress for uid %s)\n' "$nft_file" "$preview_uid"
    render_nft_ruleset "$preview_uid"
    exit 0
fi

if [[ "$(id -u)" -ne 0 ]]; then
    printf 'setup-sandbox.sh: must run as root to provision users, sudoers, and firewall (use --dry-run or --check)\n' >&2
    exit 1
fi

if ! bot_uid=$(id -u "$bot_user" 2>/dev/null); then
    printf 'setup-sandbox.sh: bot user %s does not exist\n' "$bot_user" >&2
    exit 1
fi
if [[ "$bot_uid" == "0" ]]; then
    printf 'setup-sandbox.sh: bot user %s must not have uid 0\n' "$bot_user" >&2
    exit 2
fi

for sys_user in "$sandbox_user" "$proxy_user"; do
    if ! id -u "$sys_user" >/dev/null 2>&1; then
        useradd --system --shell /usr/sbin/nologin --create-home "$sys_user"
    fi
done

sandbox_uid=$(id -u "$sandbox_user")
proxy_uid=$(id -u "$proxy_user")
if [[ "$sandbox_uid" == "0" || "$proxy_uid" == "0" ||
    "$bot_uid" == "$sandbox_uid" || "$bot_uid" == "$proxy_uid" || "$sandbox_uid" == "$proxy_uid" ]]; then
    printf 'setup-sandbox.sh: bot (%s), sandbox (%s), and proxy (%s) must have distinct nonzero UIDs\n' \
        "$bot_uid" "$sandbox_uid" "$proxy_uid" >&2
    exit 2
fi

usermod -aG "$sandbox_user" "$bot_user"
install -d -o "$bot_user" -g "$sandbox_user" -m 0750 "$sandbox_work_base"
install -d -o "$proxy_user" -g "$proxy_user" -m 0700 "$proxy_state_dir" "$proxy_state_dir/cache"
install -d -o "$proxy_user" -g "$proxy_user" -m 0700 "$proxy_secret_dir"

install -d -o root -g root -m 0755 "$(dirname -- "$sandbox_conf")" "$(dirname -- "$sandbox_check_bin")"

tmp_conf=$(mktemp "${sandbox_conf}.tmp.XXXXXXXX")
tmp_check=$(mktemp "${sandbox_check_bin}.tmp.XXXXXXXX")
tmp_sudoers=$(mktemp "${sudoers_file}.tmp.XXXXXXXX")
trap 'rm -f -- "$tmp_conf" "$tmp_check" "$tmp_sudoers"' EXIT

render_sandbox_conf >"$tmp_conf"
chown root:root "$tmp_conf"
chmod 0644 "$tmp_conf"
mv -f -- "$tmp_conf" "$sandbox_conf"

render_sandbox_check_script >"$tmp_check"
chown root:root "$tmp_check"
chmod 0755 "$tmp_check"
mv -f -- "$tmp_check" "$sandbox_check_bin"

render_sudoers >"$tmp_sudoers"
chown root:root "$tmp_sudoers"
chmod 0440 "$tmp_sudoers"
if ! visudo -cf "$tmp_sudoers" >/dev/null; then
    printf 'setup-sandbox.sh: visudo rejected generated sudoers file\n' >&2
    exit 1
fi
mv -f -- "$tmp_sudoers" "$sudoers_file"

if command -v nft >/dev/null 2>&1; then
    mkdir -p -- "$nft_dir"
    tmp_nft=$(mktemp "${nft_file}.tmp.XXXXXXXX")
    render_nft_ruleset "$sandbox_uid" >"$tmp_nft"
    chmod 0644 "$tmp_nft"
    mv -f -- "$tmp_nft" "$nft_file"
    if [[ -f "$nft_conf" ]] && ! grep -Fq "$nft_file" "$nft_conf"; then
        printf '\ninclude "%s"\n' "$nft_file" >>"$nft_conf"
    fi
    if ! nft -f "$nft_file"; then
        printf 'setup-sandbox.sh: Gate C firewall error: kernel refused atomic nftables UID egress rules for %s (uid %s)\n' \
            "$sandbox_user" "$sandbox_uid" >&2
        exit 1
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable nftables >/dev/null 2>&1 || true
    fi
elif command -v iptables >/dev/null 2>&1; then
    if ! iptables -C OUTPUT -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP 2>/dev/null; then
        if ! iptables -I OUTPUT 1 -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP; then
            printf 'setup-sandbox.sh: Gate C firewall error: kernel refused iptables UID egress rule for %s (uid %s)\n' \
                "$sandbox_user" "$sandbox_uid" >&2
            exit 1
        fi
    fi
    if [[ -f "$ipv6_proc" ]]; then
        if ! command -v ip6tables >/dev/null 2>&1; then
            printf 'setup-sandbox.sh: Gate C firewall error: IPv6 is enabled but ip6tables is missing\n' >&2
            exit 1
        fi
        if ! ip6tables -C OUTPUT -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP 2>/dev/null; then
            if ! ip6tables -I OUTPUT 1 -m owner --uid-owner "$sandbox_uid" ! -o lo -j DROP; then
                printf 'setup-sandbox.sh: Gate C firewall error: kernel refused ip6tables UID egress rule for %s (uid %s)\n' \
                    "$sandbox_user" "$sandbox_uid" >&2
                exit 1
            fi
        fi
    fi
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || true
    elif [[ -d /etc/iptables ]]; then
        iptables-save >/etc/iptables/rules.v4 2>/dev/null || true
        if [[ -f "$ipv6_proc" ]] && command -v ip6tables-save >/dev/null 2>&1; then
            ip6tables-save >/etc/iptables/rules.v6 2>/dev/null || true
        fi
    else
        printf 'setup-sandbox.sh: warning: iptables rules installed without persistence (install nftables or netfilter-persistent)\n' >&2
    fi
else
    printf 'setup-sandbox.sh: Gate C firewall error: neither nft nor iptables is installed\n' >&2
    exit 1
fi

printf 'setup-sandbox.sh: provisioned sandbox (%s, uid %s), proxy (%s, uid %s), root verifier, sudoers, and atomic loopback-only egress\n' \
    "$sandbox_user" "$sandbox_uid" "$proxy_user" "$proxy_uid"
