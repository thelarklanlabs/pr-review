#!/usr/bin/env bash
# Enroll a repository in bot review: merge settings, bot access, and the "main protection" ruleset.
# The command is idempotent. Run it again after a transfer or when the App changes.
#
# usage: enroll-repo.sh OWNER/REPO --app-id ID [--check NAME[:INTEGRATION_ID]]... [--replace-checks]
#                       [--skip-install-check] [--dry-run]
#   --app-id              ID of the bot-review-quorum App installed for OWNER. The ruleset requires its check.
#   --check               Another required check. The default integration is GitHub Actions (15368).
#   --replace-checks      Drop the CI checks of the existing ruleset. By default the script keeps them.
#   --skip-install-check  Skip the check that the App is installed for OWNER. Use it only after you confirm that.
#   --dry-run             Print the ruleset and the planned API calls. Change nothing.
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
template="${ENROLL_RULESET_TEMPLATE:-$repo_dir/github/rulesets/main.json}"
bots=(larkbot-codex larkbot-claude larkbot-gemini)
actions_integration_id=15368

usage() {
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

fail() {
    printf 'enroll-repo.sh: %s\n' "$*" >&2
    exit 1
}

repo="${1:-}"
[[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { usage; exit 2; }
shift

app_id=""
dry_run=0
replace_checks=0
skip_install_check=0
checks_json='[]'
while (($# > 0)); do
    case "$1" in
        --app-id)
            app_id="${2:-}"
            shift 2
            ;;
        --check)
            spec="${2:-}"
            shift 2
            name="${spec%%:*}"
            integration="$actions_integration_id"
            if [[ "$spec" == *:* ]]; then
                integration="${spec##*:}"
            fi
            [[ "$name" =~ ^[A-Za-z0-9._\ -]+$ && "$integration" =~ ^[0-9]+$ ]] ||
                fail "invalid --check value: $spec"
            checks_json=$(jq -c --arg name "$name" --argjson id "$integration" \
                '. + [{context: $name, integration_id: $id}]' <<<"$checks_json")
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --replace-checks)
            replace_checks=1
            shift
            ;;
        --skip-install-check)
            skip_install_check=1
            shift
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done
[[ "$app_id" =~ ^[0-9]+$ ]] || fail "--app-id must be the numeric App ID"
[[ -f "$template" ]] || fail "ruleset template not found: $template"

run() {
    if ((dry_run == 1)); then
        printf 'would run: gh %s\n' "$*"
    else
        gh "$@"
    fi
}

visibility=$(gh api "repos/$repo" --jq '.visibility') || fail "cannot read $repo"
printf '%s (%s)\n' "$repo" "$visibility"

# The ruleset will require a check from this App. If the App is not installed for the repository,
# that check can never pass and every pull request is blocked. Confirm it before any change.
owner="${repo%%/*}"
if ((skip_install_check == 0)); then
    owner_type=$(gh api "users/$owner" --jq '.type') || fail "cannot read account $owner"
    if [[ "$owner_type" != Organization ]]; then
        fail "cannot confirm App installations on user account $owner with a personal token. Confirm that App $app_id is installed for $repo, then run again with --skip-install-check."
    fi
    # Fields joined with "|" so that an empty field (for example suspended_at) keeps its place.
    installation=$(gh api "orgs/$owner/installations" \
        --jq ".installations[] | select(.app_id == $app_id) | [.repository_selection, (.suspended_at // \"\"), (.permissions.checks // \"\"), (.permissions.pull_requests // \"\")] | join(\"|\")") ||
        fail "cannot list App installations on $owner"
    if [[ -z "$installation" ]]; then
        fail "App $app_id is not installed on $owner, so its check could never pass on $repo. Install the App or use the App of this owner."
    fi
    IFS='|' read -r selection suspended_at checks_permission pulls_permission <<<"$installation"
    # The evaluator lists pull requests and reviews, which needs pull_requests read or write.
    if [[ "$pulls_permission" != read && "$pulls_permission" != write ]]; then
        fail "App $app_id has pull_requests permission '${pulls_permission:-none}' on $owner. It needs read or write to evaluate reviews."
    fi
    if [[ -n "$suspended_at" ]]; then
        fail "App $app_id is suspended on $owner since $suspended_at, so its check could never pass on $repo. Unsuspend the installation first."
    fi
    if [[ "$checks_permission" != write ]]; then
        fail "App $app_id has checks permission '${checks_permission:-none}' on $owner. It needs write to publish bot-review-quorum."
    fi
    if [[ "$selection" != all ]]; then
        fail "App $app_id is installed on $owner for selected repositories only. Confirm that it includes $repo, then run again with --skip-install-check."
    fi
    printf 'App %s: installed on %s for all repositories\n' "$app_id" "$owner"
fi

# Do every read first. The script changes nothing until all reads and checks pass.
existing_id=""
existing='null'
kept_json='[]'
label_err_file=""
ruleset_file=""
# shellcheck disable=SC2317,SC2329 # Invoked via trap EXIT.
cleanup() {
    if [[ -n "$label_err_file" ]]; then
        rm -f -- "$label_err_file"
    fi
    if [[ -n "$ruleset_file" ]]; then
        rm -f -- "$ruleset_file"
    fi
}
trap cleanup EXIT
if [[ "$visibility" == public ]]; then
    # Read every page, and leave out rulesets inherited from the organization.
    existing_id=$(gh api --paginate "repos/$repo/rulesets?includes_parents=false" \
        --jq '.[] | select(.source_type == "Repository" and .name == "main protection") | .id' | head -n 1) ||
        fail "cannot list the rulesets of $repo"
fi

# Labels managed by bot review and PR Shepherd ("name|color|description").
managed_labels=(
    "bot-review|0e8a16|Ask the review bots to review this pull request"
    "bot-shepherd|1d76db|Opt this PR into automated PR Shepherd handling"
    "shepherd-ready|0e8a16|All required checks and bot reviews passed under PR Shepherd"
    "needs-human|d93f0b|PR Shepherd escalated this PR for human review"
)
label_err_file=$(mktemp)
missing_labels=()
managed_label_names=()
for label_spec in "${managed_labels[@]}"; do
    IFS='|' read -r label_name _ _ <<<"$label_spec"
    managed_label_names+=("$label_name")
    if label_response=$(gh api -i "repos/$repo/labels/$label_name" 2>"$label_err_file"); then
        continue
    fi
    label_status_line="${label_response%%$'\n'*}"
    label_status_line="${label_status_line%$'\r'}"
    if [[ "$label_status_line" =~ ^HTTP/[0-9]+(\.[0-9]+)?[[:space:]]+404([[:space:]]|$) ]]; then
        missing_labels+=("$label_spec")
    else
        label_error=$(<"$label_err_file")
        fail "cannot read label $label_name on $repo: ${label_error:-$label_status_line}"
    fi
done

# An update keeps what the template does not define:
# - rules of other types (for example required_signatures) stay as they are;
# - parameters that the template does not set stay as they are;
# - CI checks stay, unless --replace-checks is given.
# The template wins for the settings it defines (approvals, no bypass, squash only).
# The script does not change which branches a ruleset covers. It stops if they differ from the template.
if [[ -n "$existing_id" ]]; then
    existing=$(gh api "repos/$repo/rulesets/$existing_id") || fail "cannot read ruleset $existing_id"
    same_scope=$(jq -n --argjson existing "$existing" --slurpfile template "$template" '
        def scope: {include: ((.ref_name.include // []) | sort), exclude: ((.ref_name.exclude // []) | sort)};
        ($existing.conditions // {} | scope) == ($template[0].conditions | scope)')
    if [[ "$same_scope" != true ]]; then
        fail "ruleset \"main protection\" ($existing_id) covers branches $(jq -c '.conditions.ref_name' <<<"$existing"), not only the default branch. The script does not change branch coverage. Update that ruleset by hand."
    fi
    if [[ "$replace_checks" == 0 ]]; then
        kept_json=$(jq -c '[.rules[]? | select(.type == "required_status_checks")
            | .parameters.required_status_checks[]
            | select(.context != "bot-review-quorum")
            | {context} + (if .integration_id == null then {} else {integration_id} end)]' <<<"$existing")
    fi
fi

# The quorum check comes first. A --check value replaces a kept check with the same name.
ruleset=$(jq -c --argjson app_id "$app_id" --argjson kept "$kept_json" --argjson extra "$checks_json" \
    --argjson existing "$existing" '
    ($kept + $extra
        | reduce .[] as $check ([];
            if any(.[]; .context == $check.context)
            then map(if .context == $check.context then $check else . end)
            else . + [$check] end)) as $ci
    | . as $template
    | (if $existing == null then $template.rules
       else
           ($existing.rules | map(
               . as $live
               | ([$template.rules[] | select(.type == $live.type)] | first) as $wanted
               | if $wanted == null then $live
                 else {type: $live.type}
                      + (if ($live.parameters // $wanted.parameters) == null then {}
                         else {parameters: (($live.parameters // {}) + ($wanted.parameters // {}))} end)
                 end))
           + [$template.rules[] | select(.type as $type | all($existing.rules[]; .type != $type))]
       end) as $rules
    | $template + {rules: $rules}
    | .rules |= map(
        if .type == "required_status_checks" then
            .parameters.required_status_checks =
                ([{context: "bot-review-quorum", integration_id: $app_id}] + $ci)
        else . end)
' "$template")

if [[ "$visibility" == public ]]; then
    ruleset_file=$(mktemp)
    printf '%s\n' "$ruleset" >"$ruleset_file"
    if ((dry_run == 1)); then
        jq . "$ruleset_file"
    fi
fi

# Writes start here.
# GitHub Free allows auto-merge only on public repositories, so send the field only for them.
merge_settings=(
    -F allow_squash_merge=true
    -F allow_merge_commit=false
    -F allow_rebase_merge=false
    -F delete_branch_on_merge=true
)
auto_merge_summary="auto-merge unchanged (GitHub Free allows it only on public repositories)"
if [[ "$visibility" == public ]]; then
    merge_settings+=(-F allow_auto_merge=true)
    auto_merge_summary="auto-merge allowed"
fi
run api -X PATCH "repos/$repo" "${merge_settings[@]}" --silent
printf 'merge settings: squash only, %s, delete merged branches\n' "$auto_merge_summary"

for bot in "${bots[@]}"; do
    run api -X PUT "repos/$repo/collaborators/$bot" -f permission=push --silent
done
printf 'bot access: %s (write)\n' "${bots[*]}"

for label_spec in "${missing_labels[@]}"; do
    IFS='|' read -r label_name label_color label_description <<<"$label_spec"
    run api -X POST "repos/$repo/labels" \
        -f name="$label_name" \
        -f color="$label_color" \
        -f description="$label_description" \
        --silent
done
label_summary=$(printf '%s, ' "${managed_label_names[@]}")
printf 'labels: %s\n' "${label_summary%, }"

if [[ "$visibility" != public ]]; then
    printf 'ruleset: skipped. GitHub Free enforces rulesets only on public repositories.\n'
    printf 'bot-review-quorum is advisory on %s.\n' "$repo"
    exit 0
fi

if [[ -n "$existing_id" ]]; then
    run api -X PUT "repos/$repo/rulesets/$existing_id" --input "$ruleset_file" --silent
    printf 'ruleset: updated "main protection" (%s)\n' "$existing_id"
else
    run api -X POST "repos/$repo/rulesets" --input "$ruleset_file" --silent
    printf 'ruleset: created "main protection"\n'
fi
printf 'required checks: %s\n' "$(jq -r '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | join(", ")' "$ruleset_file")"
