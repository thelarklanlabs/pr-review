#!/usr/bin/env bash
# Crontab text keeps $HOME literal so the cron shell expands it at run time.
# shellcheck disable=SC2016
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
default_upstream=https://github.com/thelarklanlabs/pr-review.git

usage() {
    printf 'usage: %s --role codex|claude|gemini|services|shepherd [--print-crontab] [--no-crontab]\n' "$0" >&2
}

role=""
print_crontab=0
no_crontab=0

while (($# > 0)); do
    case "$1" in
        --role)
            (($# >= 2)) || {
                usage
                exit 2
            }
            role="$2"
            shift 2
            ;;
        --print-crontab)
            print_crontab=1
            shift
            ;;
        --no-crontab)
            no_crontab=1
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

case "$role" in
    codex | claude | gemini | services | shepherd) ;;
    *)
        usage
        exit 2
        ;;
esac

host_env="$repo_dir/hosts/${role}.env"
[[ -f "$host_env" ]] || {
    printf 'install.sh: missing host config: %s\n' "$host_env" >&2
    exit 1
}

PR_REVIEW_CRON_SCHEDULE=""
PR_REVIEW_PROVIDER=""
PR_REVIEW_WRAPPER_SUBMIT=""
PR_REVIEW_SANDBOX_USER=""
PR_REVIEW_PROXY_ENABLED=""
PR_REVIEW_PROXY_USER=""
PR_REVIEW_EGRESS_REQUIRED=""
PR_REVIEW_REVIEWER=""
PR_REVIEW_COHORT=""
PR_REVIEW_CODEX_MODEL=""
PR_REVIEW_CODEX_EFFORT=""
PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT=""
PR_REVIEW_CLAUDE_MODEL=""
PR_REVIEW_CLAUDE_EFFORT=""
PR_REVIEW_GEMINI_DRIVER=""
PR_REVIEW_GEMINI_MODEL=""
PR_REVIEW_ANTIGRAVITY_MODEL=""
PR_REVIEW_ANTIGRAVITY_EFFORT=""
PR_REVIEW_GEMINI_FALLBACK_MODEL=""
PR_REVIEW_PATH=""
PR_REVIEW_ALERT_REPO=""
PR_REVIEW_OWNER=""
PR_REVIEW_LABEL=""
QUORUM_CONFIG_FILE=""
QUORUM_CONFIG_FILES=""
PR_REVIEW_UPDATE_LOCK=""
PR_SHEPHERD_CRON_SCHEDULE=""
PR_SHEPHERD_CONFIG_FILE=""

for setting in PR_REVIEW_{CODEX,CLAUDE,ANTIGRAVITY,GEMINI}_DELTA_{MODEL,EFFORT}; do
    printf -v "$setting" '%s' ""
done

# shellcheck source=/dev/null
source "$host_env"

explicit_host_override=0
if [[ -n "${PR_REVIEW_HOST_OVERRIDE_FILE:-}" ]]; then
    explicit_host_override=1
    host_override_file="$PR_REVIEW_HOST_OVERRIDE_FILE"
else
    host_override_file="$HOME/.config/pr-review/host.env"
fi

if [[ "$role" != "shepherd" || "$explicit_host_override" == 1 ]]; then
    if [[ -e "$host_override_file" || -L "$host_override_file" ]]; then
        if [[ -L "$host_override_file" || ! -f "$host_override_file" ]]; then
            printf 'install.sh: host override path must be a regular file: %s\n' "$host_override_file" >&2
            exit 1
        fi
        if [[ -n "$(find "$host_override_file" -maxdepth 0 -perm /022 -print -quit)" ]]; then
            printf 'install.sh: host override file permissions are too broad; run chmod 600 on %s\n' "$host_override_file" >&2
            exit 1
        fi
        # shellcheck source=/dev/null
        source "$host_override_file"
    elif (( explicit_host_override == 1 )); then
        printf 'install.sh: missing host override file: %s\n' "$host_override_file" >&2
        exit 1
    fi
fi

for setting in PR_REVIEW_{CODEX,CLAUDE,ANTIGRAVITY}_{MODEL,EFFORT,DELTA_MODEL,DELTA_EFFORT} \
    PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT PR_REVIEW_GEMINI_MODEL PR_REVIEW_GEMINI_DELTA_MODEL \
    PR_REVIEW_GEMINI_DELTA_EFFORT PR_REVIEW_GEMINI_FALLBACK_MODEL; do
    value="${!setting}"
    if [[ -n "$value" && ! "$value" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        printf 'install.sh: unsafe value for %s\n' "$setting" >&2
        exit 1
    fi
done

if [[ -n "$PR_REVIEW_WRAPPER_SUBMIT" && ! "$PR_REVIEW_WRAPPER_SUBMIT" =~ ^[01]$ ]]; then
    printf 'install.sh: PR_REVIEW_WRAPPER_SUBMIT must be 0 or 1\n' >&2
    exit 2
fi

if [[ -n "$PR_REVIEW_SANDBOX_USER" ]]; then
    if [[ ! "$PR_REVIEW_SANDBOX_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ || "$PR_REVIEW_SANDBOX_USER" == "root" ]]; then
        printf 'install.sh: PR_REVIEW_SANDBOX_USER must be a valid non-root Linux username\n' >&2
        exit 2
    fi
    if [[ "$PR_REVIEW_WRAPPER_SUBMIT" != 1 ]]; then
        printf 'install.sh: PR_REVIEW_SANDBOX_USER requires PR_REVIEW_WRAPPER_SUBMIT=1\n' >&2
        exit 2
    fi
fi

if [[ -n "$PR_REVIEW_PROXY_ENABLED" && ! "$PR_REVIEW_PROXY_ENABLED" =~ ^[01]$ ]]; then
    printf 'install.sh: PR_REVIEW_PROXY_ENABLED must be 0 or 1\n' >&2
    exit 2
fi

if [[ -n "$PR_REVIEW_PROXY_USER" ]]; then
    if [[ ! "$PR_REVIEW_PROXY_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ || "$PR_REVIEW_PROXY_USER" == "root" ]]; then
        printf 'install.sh: PR_REVIEW_PROXY_USER must be a valid non-root Linux username\n' >&2
        exit 2
    fi
fi

if [[ -n "$PR_REVIEW_SANDBOX_USER" && -n "$PR_REVIEW_PROXY_USER" && "$PR_REVIEW_SANDBOX_USER" == "$PR_REVIEW_PROXY_USER" ]]; then
    printf 'install.sh: PR_REVIEW_SANDBOX_USER and PR_REVIEW_PROXY_USER must be distinct\n' >&2
    exit 2
fi

if [[ -n "$PR_REVIEW_SANDBOX_USER" || -n "$PR_REVIEW_PROXY_USER" ]]; then
    caller_uid=$(id -u)
    if [[ "$caller_uid" == "0" ]]; then
        printf 'install.sh: do not install sandbox/proxy role crontabs as uid 0\n' >&2
        exit 2
    fi
    sb_uid=""
    px_uid=""
    if [[ -n "$PR_REVIEW_SANDBOX_USER" ]] && sb_uid=$(id -u "$PR_REVIEW_SANDBOX_USER" 2>/dev/null); then
        if [[ "$sb_uid" == "0" || "$sb_uid" == "$caller_uid" ]]; then
            printf 'install.sh: PR_REVIEW_SANDBOX_USER (%s) must resolve to a distinct nonzero UID\n' "$PR_REVIEW_SANDBOX_USER" >&2
            exit 2
        fi
    fi
    if [[ -n "$PR_REVIEW_PROXY_USER" ]] && px_uid=$(id -u "$PR_REVIEW_PROXY_USER" 2>/dev/null); then
        if [[ "$px_uid" == "0" || "$px_uid" == "$caller_uid" ]]; then
            printf 'install.sh: PR_REVIEW_PROXY_USER (%s) must resolve to a distinct nonzero UID\n' "$PR_REVIEW_PROXY_USER" >&2
            exit 2
        fi
    fi
    if [[ -n "$sb_uid" && -n "$px_uid" && "$sb_uid" == "$px_uid" ]]; then
        printf 'install.sh: PR_REVIEW_SANDBOX_USER and PR_REVIEW_PROXY_USER share uid %s\n' "$sb_uid" >&2
        exit 2
    fi
fi

if [[ -n "$PR_REVIEW_EGRESS_REQUIRED" && ! "$PR_REVIEW_EGRESS_REQUIRED" =~ ^[01]$ ]]; then
    printf 'install.sh: PR_REVIEW_EGRESS_REQUIRED must be 0 or 1\n' >&2
    exit 2
fi

if [[ "$PR_REVIEW_PROVIDER" == gemini && "$PR_REVIEW_PROXY_ENABLED" == 1 && "${PR_REVIEW_GEMINI_DRIVER:-agy}" == agy ]]; then
    printf 'install.sh: PR_REVIEW_PROXY_ENABLED=1 with provider=gemini requires PR_REVIEW_GEMINI_DRIVER=gemini\n' >&2
    exit 2
fi

render_cron_block() {
    local update_lock="${PR_REVIEW_UPDATE_LOCK:-\$HOME/.cache/pr-review/cron.lock}"
    local runner_cmd="" delta_prefix="" setting

    if [[ "$role" == "services" ]]; then
        # One quorum pass per GitHub App installation, each with its own lock, log, and status file.
        # bin/pr-review-health reads the status file of each installation to judge its last poll.
        local config_files="${QUORUM_CONFIG_FILES:-$QUORUM_CONFIG_FILE}"
        local config_file config_name line
        local -a config_list=()
        read -r -a config_list <<<"$config_files"
        if ((${#config_list[@]} == 0)); then
            printf 'install.sh: services role needs QUORUM_CONFIG_FILES\n' >&2
            return 1
        fi
        # The updater holds every quorum lock, so it never replaces the checkout during a quorum pass.
        # The lock list uses ":" as separator, so a path with a space stays one path.
        # Schedule only the configs that exist, so an organization-only rebuild has no failing job.
        update_lock=""
        for config_file in "${config_list[@]}"; do
            config_name=$(basename -- "$config_file" .env)
            if [[ ! "$config_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
                printf 'install.sh: unsafe quorum config name: %s\n' "$config_file" >&2
                return 1
            fi
            if [[ ! -f "${config_file/\$HOME/$HOME}" ]]; then
                printf 'install.sh: not scheduling %s: the file does not exist\n' "$config_file" >&2
                continue
            fi
            line=$(printf '%s /usr/bin/flock -n "$HOME/.cache/pr-review-quorum/%s.lock" /usr/bin/env QUORUM_CONFIG_FILE="%s" QUORUM_STATUS_FILE="$HOME/.local/state/pr-review-quorum/%s.status" "%s/bin/pr-review-quorum" >>"$HOME/.local/state/pr-review-quorum/%s.log" 2>&1' \
                "$PR_REVIEW_CRON_SCHEDULE" "$config_name" "$config_file" "$config_name" "$repo_dir" "$config_name")
            runner_cmd+="${runner_cmd:+$'\n'}$line"
            update_lock+="${update_lock:+:}\$HOME/.cache/pr-review-quorum/$config_name.lock"
        done
        if [[ -z "$runner_cmd" ]]; then
            printf 'install.sh: no quorum config in QUORUM_CONFIG_FILES exists. Create one first (docs/recreate.md, section 1).\n' >&2
            return 1
        fi
    elif [[ "$role" == "shepherd" ]]; then
        if [[ -z "$PR_SHEPHERD_CRON_SCHEDULE" || "$PR_SHEPHERD_CRON_SCHEDULE" == *$'\n'* || "$PR_SHEPHERD_CRON_SCHEDULE" == *';'* ]]; then
            printf 'install.sh: unsafe or empty PR_SHEPHERD_CRON_SCHEDULE\n' >&2
            return 1
        fi
        if [[ -z "$PR_SHEPHERD_CONFIG_FILE" || ! "$PR_SHEPHERD_CONFIG_FILE" =~ ^[A-Za-z0-9._/\$~-]+$ || "$PR_SHEPHERD_CONFIG_FILE" == *".."* ]]; then
            printf 'install.sh: unsafe or empty PR_SHEPHERD_CONFIG_FILE\n' >&2
            return 1
        fi
        update_lock="${PR_REVIEW_UPDATE_LOCK:-\$HOME/.cache/pr-shepherd/preflight.lock}"
        runner_cmd=$(printf '%s /usr/bin/flock -n "$HOME/.cache/pr-shepherd/preflight.lock" /usr/bin/env PATH="%s" PR_REVIEW_ROLE=shepherd PR_SHEPHERD_CONFIG_FILE="%s" "%s/bin/pr-shepherd-preflight" >>"$HOME/.local/state/pr-shepherd/preflight.log" 2>&1' \
            "$PR_SHEPHERD_CRON_SCHEDULE" "$PR_REVIEW_PATH" "$PR_SHEPHERD_CONFIG_FILE" "$repo_dir")
    else
        local -a env_parts=(
            "PR_REVIEW_PROVIDER=$PR_REVIEW_PROVIDER"
            "PR_REVIEW_REVIEWER=$PR_REVIEW_REVIEWER"
        )
        if [[ -n "$PR_REVIEW_WRAPPER_SUBMIT" ]]; then
            env_parts+=("PR_REVIEW_WRAPPER_SUBMIT=$PR_REVIEW_WRAPPER_SUBMIT")
        fi
        if [[ -n "$PR_REVIEW_SANDBOX_USER" ]]; then
            env_parts+=("PR_REVIEW_SANDBOX_USER=$PR_REVIEW_SANDBOX_USER")
        fi
        if [[ -n "$PR_REVIEW_PROXY_ENABLED" ]]; then
            env_parts+=("PR_REVIEW_PROXY_ENABLED=$PR_REVIEW_PROXY_ENABLED")
        fi
        if [[ -n "$PR_REVIEW_PROXY_USER" ]]; then
            env_parts+=("PR_REVIEW_PROXY_USER=$PR_REVIEW_PROXY_USER")
        fi
        if [[ -n "$PR_REVIEW_EGRESS_REQUIRED" ]]; then
            env_parts+=("PR_REVIEW_EGRESS_REQUIRED=$PR_REVIEW_EGRESS_REQUIRED")
        fi
        if [[ -n "$PR_REVIEW_COHORT" ]]; then
            env_parts+=("PR_REVIEW_COHORT=$PR_REVIEW_COHORT")
        fi
        if [[ -n "$PR_REVIEW_LABEL" ]]; then
            env_parts+=("PR_REVIEW_LABEL=$PR_REVIEW_LABEL")
        fi
        if [[ -n "$PR_REVIEW_OWNER" ]]; then
            env_parts+=("PR_REVIEW_OWNER=$PR_REVIEW_OWNER")
        fi
        case "$PR_REVIEW_PROVIDER" in
            codex)
                env_parts+=(
                    "PR_REVIEW_CODEX_MODEL=$PR_REVIEW_CODEX_MODEL"
                    "PR_REVIEW_CODEX_EFFORT=$PR_REVIEW_CODEX_EFFORT"
                )
                if [[ -n "$PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT" ]]; then
                    env_parts+=("PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT=$PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT")
                fi
                delta_prefix=PR_REVIEW_CODEX
                ;;
            claude)
                env_parts+=(
                    "PR_REVIEW_CLAUDE_MODEL=$PR_REVIEW_CLAUDE_MODEL"
                    "PR_REVIEW_CLAUDE_EFFORT=$PR_REVIEW_CLAUDE_EFFORT"
                )
                delta_prefix=PR_REVIEW_CLAUDE
                ;;
            gemini)
                env_parts+=(
                    "PR_REVIEW_GEMINI_DRIVER=$PR_REVIEW_GEMINI_DRIVER"
                )
                if [[ -n "$PR_REVIEW_GEMINI_MODEL" ]]; then
                    env_parts+=("PR_REVIEW_GEMINI_MODEL=$PR_REVIEW_GEMINI_MODEL")
                fi
                env_parts+=(
                    "PR_REVIEW_ANTIGRAVITY_MODEL=$PR_REVIEW_ANTIGRAVITY_MODEL"
                    "PR_REVIEW_ANTIGRAVITY_EFFORT=\"${PR_REVIEW_ANTIGRAVITY_EFFORT:-}\""
                    "PR_REVIEW_GEMINI_FALLBACK_MODEL=\"${PR_REVIEW_GEMINI_FALLBACK_MODEL:-}\""
                )
                if [[ "${PR_REVIEW_GEMINI_DRIVER:-agy}" == gemini ]]; then
                    delta_prefix=PR_REVIEW_GEMINI
                elif [[ "$role" == "shepherd" ]]; then
        if [[ -z "$PR_SHEPHERD_CRON_SCHEDULE" || "$PR_SHEPHERD_CRON_SCHEDULE" == *$'\n'* || "$PR_SHEPHERD_CRON_SCHEDULE" == *';'* ]]; then
            printf 'install.sh: unsafe or empty PR_SHEPHERD_CRON_SCHEDULE\n' >&2
            return 1
        fi
        if [[ -z "$PR_SHEPHERD_CONFIG_FILE" || ! "$PR_SHEPHERD_CONFIG_FILE" =~ ^[A-Za-z0-9._/\$~-]+$ || "$PR_SHEPHERD_CONFIG_FILE" == *".."* ]]; then
            printf 'install.sh: unsafe or empty PR_SHEPHERD_CONFIG_FILE\n' >&2
            return 1
        fi
        update_lock="${PR_REVIEW_UPDATE_LOCK:-\$HOME/.cache/pr-shepherd/preflight.lock}"
        runner_cmd=$(printf '%s /usr/bin/flock -n "$HOME/.cache/pr-shepherd/preflight.lock" /usr/bin/env PATH="%s" PR_REVIEW_ROLE=shepherd PR_SHEPHERD_CONFIG_FILE="%s" "%s/bin/pr-shepherd-preflight" >>"$HOME/.local/state/pr-shepherd/preflight.log" 2>&1' \
            "$PR_SHEPHERD_CRON_SCHEDULE" "$PR_REVIEW_PATH" "$PR_SHEPHERD_CONFIG_FILE" "$repo_dir")
    else
                    delta_prefix=PR_REVIEW_ANTIGRAVITY
                fi
                ;;
        esac
        if [[ -n "$delta_prefix" ]]; then
            for setting in "${delta_prefix}_DELTA_MODEL" "${delta_prefix}_DELTA_EFFORT"; do
                if [[ -n "${!setting}" ]]; then
                    env_parts+=("$setting=${!setting}")
                elif [[ "$setting" == PR_REVIEW_ANTIGRAVITY_DELTA_EFFORT && -n "$PR_REVIEW_ANTIGRAVITY_DELTA_MODEL" ]]; then
                    env_parts+=("$setting=\"\"")
                fi
            done
        fi
        env_parts+=(
            "PR_REVIEW_PATH=\"$PR_REVIEW_PATH\""
            "PR_REVIEW_ALERT_REPO=$PR_REVIEW_ALERT_REPO"
        )
        runner_cmd=$(printf '%s /usr/bin/flock -n "$HOME/.cache/pr-review/cron.lock" /usr/bin/env %s "%s/bin/pr-review-cron"' \
            "$PR_REVIEW_CRON_SCHEDULE" "${env_parts[*]}" "$repo_dir")
    fi

    # The updater pulls from the same URL as the origin remote of this clone.
    # To move the repository, run "git remote set-url origin <url>" and then run install.sh again.
    local upstream
    upstream=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || true)
    upstream="${upstream:-$default_upstream}"
    if [[ ! "$upstream" =~ ^https://[A-Za-z0-9._/-]+$ ]]; then
        printf 'install.sh: origin remote must be an https URL: %s\n' "$upstream" >&2
        return 1
    fi

    local update_cmd
    update_cmd=$(printf '19 * * * * /usr/bin/env PR_REVIEW_ROLE=%s PR_REVIEW_UPDATE_SOURCE="%s" PR_REVIEW_UPDATE_UPSTREAM=%s PR_REVIEW_UPDATE_LOCK="%s" "%s/bin/pr-review-update"' \
        "$role" "$repo_dir" "$upstream" "$update_lock" "$repo_dir")

    printf '# BEGIN pr-review\n%s\n%s\n# END pr-review\n' "$runner_cmd" "$update_cmd"
}

if ((print_crontab == 1)); then
    render_cron_block
    exit 0
fi

mkdir -p "$HOME/.local/state/pr-review-update"
if [[ "$role" == "services" ]]; then
    mkdir -p "$HOME/.cache/pr-review-quorum" "$HOME/.local/state/pr-review-quorum"
elif [[ "$role" == "shepherd" ]]; then
    mkdir -p "$HOME/.cache/pr-shepherd" \
        "$HOME/.local/share/pr-shepherd/repos" \
        "$HOME/.local/state/pr-shepherd/prs" \
        "$HOME/.local/state/pr-shepherd/preflight" \
        "$HOME/.local/state/pr-shepherd/locks" \
        "$HOME/projects/efforts/pr-shepherd"
else
    mkdir -p "$HOME/.cache/pr-review" "$HOME/.local/state/pr-review" \
        "$HOME/.local/share/pr-review/work/repos" "$HOME/.local/share/pr-review/work/prs"
fi

if ((no_crontab == 1)); then
    printf 'Prepared %s directories without modifying crontab.\n' "$role"
    exit 0
fi

existing_crontab=$(crontab -l 2>/dev/null || true)
cleaned_crontab=$(awk '
    /^# BEGIN pr-review$/ { skip = 1; next }
    /^# END pr-review$/ { skip = 0; next }
    !skip { print }
' <<<"$existing_crontab")

header_lines=""
if ! grep -Eq '^SHELL=' <<<"$cleaned_crontab"; then
    header_lines+=$'SHELL=/bin/bash\n'
fi
if ! grep -Eq '^PATH=' <<<"$cleaned_crontab"; then
    header_lines+=$'PATH=/usr/local/bin:/usr/bin:/bin\n'
fi

tmp_crontab=$(mktemp)
trap 'rm -f -- "$tmp_crontab"' EXIT

# Render the block once. The schedule files below must match the block that cron gets.
cron_block=$(render_cron_block)
{
    if [[ -n "$header_lines" ]]; then
        printf '%s' "$header_lines"
    fi
    if [[ -n "$cleaned_crontab" ]]; then
        printf '%s\n' "$cleaned_crontab"
    fi
    printf '%s\n' "$cron_block"
} >"$tmp_crontab"

crontab "$tmp_crontab"

# Record when each quorum poll was first scheduled.
# bin/pr-review-health gives a new poll this much time to write its first status file.
if [[ "$role" == "services" ]]; then
    while IFS= read -r status_path; do
        scheduled_file="${status_path/\$HOME/$HOME}"
        scheduled_file="${scheduled_file%.status}.scheduled"
        [[ -e "$scheduled_file" ]] || : >"$scheduled_file"
    done < <(grep -oE 'QUORUM_STATUS_FILE="[^"]+"' <<<"$cron_block" | cut -d'"' -f2)
fi
printf 'Installed pr-review %s schedule from %s\n' "$role" "$repo_dir"
