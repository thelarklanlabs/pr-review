#!/usr/bin/env bash
# Run bin/pr-review-health on each host role (Proxmox SSH by default, or WSL), then list open [bot-health] issues.
# Each host runs the copy of bin/pr-review-health from this clone, so a host with an old clone still gets the current checks.
set -uo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
health_script="$repo_dir/bin/pr-review-health"
ssh_bin="${PR_REVIEW_SSH_BIN:-ssh}"
wsl_bin="${PR_REVIEW_WSL_BIN:-wsl.exe}"
alert_repo="${PR_REVIEW_ALERT_REPO:-thelarklanlabs/pr-review}"

transport="${PR_REVIEW_HOST_TRANSPORT:-}"
if [[ -z "$transport" ]]; then
    # Keep existing callers that set PR_REVIEW_WSL_BIN working without explicit --transport wsl.
    if [[ -n "${PR_REVIEW_WSL_BIN:-}" ]]; then
        transport=wsl
    else
        transport=ssh
    fi
fi

usage() {
    printf 'usage: %s [--transport ssh|wsl] [--no-latest] [--check-ruleset OWNER/REPO[:APP_ID]]... [ROLE[=HOST] ...]\n' "$0" >&2
    printf 'The default targets are services, codex, claude, and gemini (pass shepherd explicitly to check garage-t3).\n' >&2
    printf 'SSH targets default to garage-pr-<role> (garage-t3 for shepherd). WSL targets default to <role>.\n' >&2
}

shell_quote() {
    local value="$1"
    if [[ "$value" =~ ^[A-Za-z0-9._/:=-]+$ ]]; then
        printf '%s' "$value"
    else
        printf "'%s'" "${value//\'/\'\\\'\'}"
    fi
}

health_args=()
targets=()
while (($# > 0)); do
    case "$1" in
        --transport)
            (($# >= 2)) || {
                usage
                exit 2
            }
            transport="$2"
            shift 2
            ;;
        --no-latest)
            health_args+=(--no-latest)
            shift
            ;;
        --check-ruleset)
            (($# >= 2)) || {
                usage
                exit 2
            }
            health_args+=(--check-ruleset "$2")
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            usage
            exit 2
            ;;
        *)
            targets+=("$1")
            shift
            ;;
    esac
done
case "$transport" in
    ssh | wsl) ;;
    *)
        printf 'check-hosts.sh: unknown transport: %s (expected ssh or wsl)\n' "$transport" >&2
        exit 2
        ;;
esac
if ((${#targets[@]} == 0)); then
    targets=(services codex claude gemini)
fi

problems=0
for target in "${targets[@]}"; do
    if [[ "$target" == *=* ]]; then
        role="${target%%=*}"
        host="${target#*=}"
        if [[ -z "$host" ]]; then
            printf 'check-hosts.sh: missing host for role: %s\n' "$role" >&2
            exit 2
        fi
    else
        role="$target"
        if [[ "$transport" == ssh ]]; then
            if [[ "$role" == shepherd ]]; then
                host="garage-t3"
            else
                host="garage-pr-$role"
            fi
        else
            host="$role"
        fi
    fi
    case "$role" in
        codex | claude | gemini | services | shepherd) ;;
        *)
            printf 'check-hosts.sh: unknown role: %s\n' "$role" >&2
            exit 2
            ;;
    esac

    if [[ "$transport" == ssh ]]; then
        printf '\n== %s (SSH host %s)\n' "$role" "$host"
        remote_cmd="bash -s -- --role $(shell_quote "$role")"
        for arg in "${health_args[@]}"; do
            remote_cmd+=" $(shell_quote "$arg")"
        done
        if ! "$ssh_bin" -o BatchMode=yes -o ConnectTimeout=15 -- "$host" "$remote_cmd" <"$health_script"; then
            problems=$((problems + 1))
        fi
    else
        printf '\n== %s (WSL distribution %s)\n' "$role" "$host"
        # "--cd /" stops a warning when the current folder has no path in the target distribution.
        if ! "$wsl_bin" -d "$host" --cd / -- bash -s -- --role "$role" "${health_args[@]}" <"$health_script"; then
            problems=$((problems + 1))
        fi
    fi
done

printf '\n== open [bot-health] issues in %s\n' "$alert_repo"
# A skipped issue lookup is an incomplete check, so it counts as a problem.
if ! command -v gh >/dev/null 2>&1; then
    printf 'FAIL gh is not installed here; cannot list the issues, so the check is incomplete\n'
    problems=$((problems + 1))
elif ! issues=$(gh issue list --repo "$alert_repo" --state open --search '"[bot-health]" in:title' \
    --json number,title --jq '.[] | "#\(.number) \(.title)"' 2>/dev/null); then
    printf 'FAIL cannot list issues in %s, so the check is incomplete\n' "$alert_repo"
    problems=$((problems + 1))
elif [[ -z "$issues" ]]; then
    printf 'OK   none\n'
else
    while IFS= read -r issue; do
        printf 'FAIL %s\n' "$issue"
    done <<<"$issues"
    problems=$((problems + 1))
fi

printf '\n'
if ((problems > 0)); then
    printf 'check-hosts.sh: %s problem area(s); read the FAIL lines above\n' "$problems"
    exit 1
fi
printf 'check-hosts.sh: all hosts are healthy\n'
