#!/usr/bin/env bash
# Crontab text keeps $HOME literal, as install.sh writes it.
# shellcheck disable=SC2016
set -euo pipefail

unset PR_REVIEW_ROLE PR_REVIEW_HEALTH_REPO PR_REVIEW_HEALTH_UPSTREAM \
    PR_REVIEW_HEALTH_MAX_IDLE PR_REVIEW_HEALTH_UPDATER_MAX_AGE \
    PR_REVIEW_HEALTH_REVIEW_MAX PR_REVIEW_HEALTH_REGISTRY \
    PR_REVIEW_HEALTH_REQUIRED_TOOLS PR_REVIEW_HEALTH_REPRO_TOOLS \
    PR_REVIEW_HEALTH_UPDATER_ACTIVE PR_REVIEW_HEALTH_RULESET_REPOS \
    PR_REVIEW_HOST_TRANSPORT PR_REVIEW_SSH_BIN PR_REVIEW_WSL_BIN \
    PR_REVIEW_MAX_FAILURES PR_REVIEW_MAX_RATE_LIMIT_FAILURES \
    PR_REVIEW_PROVIDER PR_REVIEW_REVIEWER PR_REVIEW_GEMINI_DRIVER \
    PR_REVIEW_SANDBOX_USER PR_REVIEW_SANDBOX_SUDOERS_FILE PR_REVIEW_HEALTH_CHECK_SANDBOX \
    PR_REVIEW_SANDBOX_CHECK_BIN PR_REVIEW_SUDO_BIN \
    PR_REVIEW_PATH QUORUM_CONFIG_FILE QUORUM_CONFIG_FILES XDG_STATE_HOME \
    PR_SHEPHERD_ACCOUNT PR_SHEPHERD_CONFIG_FILE PR_SHEPHERD_STATE_DIR \
    PR_SHEPHERD_SANDBOX_USER PR_SHEPHERD_HEALTH_MAX_AGE PR_SHEPHERD_HEALTH_LOCK_MAX_MINUTES

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
review_pid=""
cleanup() {
    if [[ -n "$review_pid" ]]; then
        pkill -P "$review_pid" 2>/dev/null || true
        kill "$review_pid" 2>/dev/null || true
    fi
    rm -rf -- "$test_dir"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        printf '%s\n' "$haystack" >&2
        fail "$message"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        printf '%s\n' "$haystack" >&2
        fail "$message"
    fi
}

# Fail when the output has a check row with this name, such as "OK   runner    ...".
# Do not match the bare name: the header line has the user and host names, and CI runs as "runner".
assert_no_row() {
    local output="$1" name="$2" message="$3"
    if grep -qE "^(OK|WARN|FAIL) +$name " <<<"$output"; then
        printf '%s\n' "$output" >&2
        fail "$message"
    fi
}

# Print a log time stamp, as pr-review-cron writes it, for a time such as "5 minutes ago".
stamp() {
    date --iso-8601=seconds -d "$1"
}

home_dir="$test_dir/home"
state_dir="$home_dir/.local/state"
fake_bin="$test_dir/bin"
mkdir -p "$home_dir" "$fake_bin" \
    "$state_dir/pr-review" "$state_dir/pr-review-update" "$state_dir/pr-review-quorum"

# The fixture clone has an https origin, so install.sh accepts it.
# The health check reads main from a local bare repository instead.
upstream="$test_dir/upstream.git"
clone="$test_dir/clone"
git init -q --bare "$upstream"
git init -q -b main "$clone"
cp -R "$project_dir/install.sh" "$project_dir/hosts" "$project_dir/bin" "$project_dir/github" "$project_dir/scripts" "$clone/"
sed -i "s|^PR_REVIEW_PATH=.*|PR_REVIEW_PATH='$fake_bin:/usr/bin:/bin'|" "$clone/hosts/codex.env"
git -C "$clone" add -A
git -C "$clone" -c user.name=test -c user.email=test@example.invalid commit -q -m fixture
git -C "$clone" push -q "$upstream" main
git -C "$clone" remote add origin https://github.com/thelarklanlabs/pr-review.git

cat >"$fake_bin/crontab" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "-l" ]] || exit 1
cat "$FAKE_CRONTAB"
EOF
cat >"$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
# Read stdin, as some real programs do, to prove that the health check keeps its script away from children.
cat >/dev/null
case "$1 $2" in
    "api user")
        [[ -n "${FAKE_GH_LOGIN:-}" ]] || exit 1
        printf '%s\n' "$FAKE_GH_LOGIN"
        ;;
    "issue list")
        [[ -z "${FAKE_GH_ISSUE_FAIL:-}" ]] || exit 1
        printf '%s' "${FAKE_GH_ISSUES:-}"
        ;;
    "api repos/"*"/rulesets?includes_parents=false")
        [[ -z "${FAKE_GH_RULESET_LIST_FAIL:-}" ]] || exit 1
        default_list='[{"id":55,"name":"main protection","source_type":"Repository"}]'
        printf '%s\n' "${FAKE_GH_RULESET_LIST:-$default_list}"
        ;;
    "api repos/"*"/rulesets/55")
        [[ -z "${FAKE_GH_RULESET_GET_FAIL:-}" ]] || exit 1
        printf '%s\n' "${FAKE_GH_RULESET_LIVE:?}"
        ;;
    *) exit 1 ;;
esac
EOF
cat >"$fake_bin/npm" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_NPM_LATEST"
EOF
cat >"$fake_bin/codex" <<'EOF'
#!/usr/bin/env bash
printf 'codex-cli 0.171.0\n'
EOF
for repro_tool in pytest node pwsh; do
    cat >"$fake_bin/$repro_tool" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
done
chmod +x "$fake_bin"/*

export HOME="$home_dir"
unset PR_REVIEW_HOST_OVERRIDE_FILE
export XDG_STATE_HOME="$state_dir"
export PATH="$fake_bin:/usr/bin:/bin"
export PR_REVIEW_HEALTH_REPO="$clone"
export PR_REVIEW_HEALTH_UPSTREAM="$upstream"
export FAKE_CRONTAB="$test_dir/crontab.txt"
export FAKE_GH_LOGIN=larkbot-codex
export FAKE_NPM_LATEST=0.171.0

{
    printf 'SHELL=/bin/bash\n'
    bash "$clone/install.sh" --role codex --print-crontab
} >"$FAKE_CRONTAB"

updater_log="$state_dir/pr-review-update/cron.log"
runner_log="$state_dir/pr-review/cron.log"
failure_file="$state_dir/pr-review/provider-failures"
printf '\n[2026-11-23T19:19:01-07:00] updater started\n[2026-11-23T19:19:03-07:00] already at verified commit abc\n' >"$updater_log"
write_clean_run() {
    printf '\n[2026-11-23T19:40:05-07:00] codex watcher started\npr-watch: checked 1 open PR(s)\n[2026-11-23T19:40:09-07:00] codex watcher finished: 0 confirmed, 0 failed, 0 paused\n' >"$runner_log"
}
write_clean_run
: >"$failure_file"

run_health() {
    local status=0
    output=$(bash "$clone/bin/pr-review-health" "$@" 2>&1) || status=$?
    return "$status"
}

# 1. A healthy codex host passes, and the role comes from the crontab.
run_health || fail "healthy host must pass: $output"
assert_contains "$output" 'pr-review-health: codex as' "role was not read from the crontab"
assert_contains "$output" 'OK   clone     at' "clone at main must pass"
assert_contains "$output" 'same as main' "clone must match main"
assert_contains "$output" 'OK   crontab   pr-review block matches' "crontab block must match"
assert_contains "$output" 'OK   updater' "updater must pass"
assert_contains "$output" 'OK   runner    codex watcher finished: 0 confirmed' "runner must pass"
assert_contains "$output" 'OK   failures  no failed review attempts' "failures must pass"
assert_contains "$output" 'OK   github    signed in as larkbot-codex' "github login must pass"
assert_contains "$output" 'OK   cli       codex 0.171.0 (latest)' "cli version must pass"
assert_contains "$output" 'OK   tools     ' "required and reproduction tools must pass"
assert_not_contains "$output" 'WARN' "healthy host has a warning"

# 2. The script works when it arrives on stdin, as scripts/check-hosts.sh sends it.
status=0
output=$(bash -s -- --role codex <"$clone/bin/pr-review-health" 2>&1) || status=$?
((status == 0)) || fail "piped health check must pass: $output"
assert_contains "$output" 'OK   cli       codex 0.171.0 (latest)' "a child read the piped script"
assert_contains "$output" 'codex: 0 failure(s), 0 warning(s)' "piped summary mismatch"

# 3. An older CLI is a warning, not a failure.
FAKE_NPM_LATEST=0.172.0 run_health || fail "an old CLI must not fail the host"
assert_contains "$output" 'WARN cli       codex 0.171.0, latest is 0.172.0' "old CLI was not reported"
FAKE_NPM_LATEST=0.170.9 run_health || fail "a newer CLI must pass"
assert_contains "$output" 'OK   cli       codex 0.171.0 (latest)' "a newer CLI than the release is current"
FAKE_NPM_LATEST=0.172.0 run_health --no-latest || fail "--no-latest must pass"
assert_contains "$output" 'OK   cli       codex 0.171.0' "--no-latest must skip the release check"

# pr-review-cron puts ~/.local/bin before PR_REVIEW_PATH, so the health check must find that copy first.
mkdir -p "$home_dir/.local/bin"
cat >"$home_dir/.local/bin/codex" <<'EOF'
#!/usr/bin/env bash
printf 'codex-cli 0.172.0\n'
EOF
chmod +x "$home_dir/.local/bin/codex"
run_health --no-latest || fail "a CLI in ~/.local/bin must pass: $output"
assert_contains "$output" 'OK   cli       codex 0.172.0' "the CLI in ~/.local/bin was not used"
rm -f "$home_dir/.local/bin/codex"

# 4. A runner that has not written for a long time fails.
touch -d '30 minutes ago' "$runner_log"
if run_health; then
    fail "an idle runner must fail"
fi
assert_contains "$output" 'FAIL runner    no run for 30 minutes' "idle runner was not reported"
write_clean_run

# 5. A fatal error stops the run before "watcher finished" and fails.
printf '\n[2026-11-23T19:41:01-07:00] codex watcher started\npr-review-cron: authenticated as someone, expected larkbot-codex\n' >>"$runner_log"
if run_health; then
    fail "a runner error must fail"
fi
assert_contains "$output" 'FAIL runner    pr-review-cron: authenticated as someone' "runner error was not reported"

# A failed review attempt writes a "pr-review-cron:" line, but the run finishes, so it only warns.
{
    printf '\n[2026-11-23T19:42:01-07:00] codex watcher started\n'
    printf '[2026-11-23T19:42:05-07:00] reviewing thelarklanlabs/example#7 at 64cf1701234 (mode=full, worktree=/w)\n'
    printf 'pr-review-cron: thelarklanlabs/example#7 was not confirmed (provider=1, before=none, after=none, head=64cf1701234)\n'
    printf '[2026-11-23T19:42:09-07:00] codex watcher finished: 0 confirmed, 1 failed, 0 paused\n'
} >>"$runner_log"
run_health || fail "a failed review attempt must only warn: $output"
assert_contains "$output" 'WARN runner    codex watcher finished: 0 confirmed, 1 failed, 0 paused; first error: pr-review-cron: thelarklanlabs/example#7 was not confirmed' \
    "failed review was not reported"
write_clean_run

# 6. An active run. A process whose command line names bin/pr-review-cron stands in for the run.
# The ": done" keeps bash from replacing itself with sleep.
start_fake_runner() {
    bash -c 'sleep 300; : done' "$clone/bin/pr-review-cron" &
    review_pid=$!
}
# The sleep child can exit first, and then its bash parent exits too. Accept a process that is gone.
stop_fake_runner() {
    pkill -P "$review_pid" 2>/dev/null || true
    kill "$review_pid" 2>/dev/null || true
    wait "$review_pid" 2>/dev/null || true
    review_pid=""
}
start_fake_runner

# A review in progress passes, even when the log is old. The time comes from the "reviewing" line.
{
    printf '\n[%s] codex watcher started\n' "$(stamp '6 minutes ago')"
    printf '[%s] reviewing thelarklanlabs/example#7 at 64cf1701234 (mode=full, worktree=/w)\n' "$(stamp '5 minutes ago')"
} >>"$runner_log"
touch -d '20 minutes ago' "$runner_log"
run_health || fail "a review in progress must pass: $output"
assert_contains "$output" 'OK   runner    review in progress for 5 minutes: reviewing thelarklanlabs/example#7 at 64cf170' \
    "review in progress was not reported"

# One run reviews each queued pull request in turn. Time only the current review, not the run.
{
    printf '\n[%s] codex watcher started\n' "$(stamp '61 minutes ago')"
    printf '[%s] reviewing o/r#1 at aaaaaaa1111 (mode=full, worktree=/w)\n' "$(stamp '60 minutes ago')"
    printf '[%s] confirmed review 11 for o/r#1 at aaaaaaa1111\n' "$(stamp '15 minutes ago')"
    printf '[%s] reviewing o/r#2 at bbbbbbb2222 (mode=full, worktree=/w)\n' "$(stamp '15 minutes ago')"
} >>"$runner_log"
touch -d '15 minutes ago' "$runner_log"
run_health || fail "the second review of a long run must pass: $output"
assert_contains "$output" 'OK   runner    review in progress for 15 minutes: reviewing o/r#2 at bbbbbbb' \
    "the second review was not timed from its own start"

# A review that runs longer than its timeout fails.
printf '\n[%s] codex watcher started\n[%s] reviewing o/r#3 at ccccccc3333 (mode=full, worktree=/w)\n' \
    "$(stamp '56 minutes ago')" "$(stamp '55 minutes ago')" >>"$runner_log"
touch -d '55 minutes ago' "$runner_log"
if run_health; then
    fail "a hung review must fail"
fi
assert_contains "$output" 'FAIL runner    review has run for 55 minutes, longer than the timeout: reviewing o/r#3 at ccccccc' \
    "hung review was not reported"

# A poll that writes its log passes. A poll that stops writing its log fails.
printf '\n[%s] codex watcher started\n' "$(stamp 'now')" >>"$runner_log"
run_health || fail "a poll in progress must pass: $output"
assert_contains "$output" 'OK   runner    run in progress, last log write 0 minutes ago' "poll in progress was not reported"
touch -d '65 minutes ago' "$runner_log"
if run_health; then
    fail "a stalled poll must fail"
fi
assert_contains "$output" 'FAIL runner    run in progress has not written its log for 65 minutes' "stalled poll was not reported"

stop_fake_runner
write_clean_run

# 7. Paused and retrying pull requests are warnings, including rate-limit cooldown records.
printf 'thelarklanlabs/example#7 64cf1701234 3\nthelarklanlabs/example#8 aaaaaaa1111 1\n' >"$failure_file"
run_health || fail "failure records must only warn"
assert_contains "$output" 'WARN failures  paused after 3 failed attempts: thelarklanlabs/example#7@64cf170' "paused review missing"
assert_contains "$output" 'WARN failures  1 pull request(s) with failed attempts that will retry' "retry count missing"
printf 'thelarklanlabs/example#9 bbbbbbb2222 4 9999999999 rate-limit\nthelarklanlabs/example#10 ccccccc3333 6 9999999999 rate-limit\n' >"$failure_file"
run_health || fail "rate-limit failure records must only warn"
assert_contains "$output" 'WARN failures  paused after 6 rate-limit attempts: thelarklanlabs/example#10@ccccccc' "rate-limit paused review missing"
assert_contains "$output" 'WARN failures  1 pull request(s) with failed attempts that will retry' "rate-limit retry count missing"
# Persisted cron limit in column 6 overrides the default limit without reading provider.env.
printf 'thelarklanlabs/example#11 ddddddd4444 3 0 rate-limit 3\n' >"$failure_file"
run_health || fail "persisted rate-limit pause record must only warn"
assert_contains "$output" 'WARN failures  paused after 3 rate-limit attempts: thelarklanlabs/example#11@ddddddd' "persisted rate-limit pause missing"
assert_not_contains "$output" 'will retry' "persisted rate-limit pause was misreported as retrying"
: >"$failure_file"

# 8. A wrong or missing GitHub login fails.
if FAKE_GH_LOGIN=someone run_health; then
    fail "a wrong login must fail"
fi
assert_contains "$output" 'FAIL github    signed in as someone, expected larkbot-codex' "wrong login was not reported"
if FAKE_GH_LOGIN="" run_health; then
    fail "a missing login must fail"
fi
assert_contains "$output" 'FAIL github    gh cannot read the signed-in account' "missing login was not reported"

# 9. Crontab problems.
cp "$FAKE_CRONTAB" "$test_dir/crontab.good"
sed -i 's/PR_REVIEW_CODEX_EFFORT=medium/PR_REVIEW_CODEX_EFFORT=high/' "$FAKE_CRONTAB"
printf '* * * * * $HOME/.local/bin/pr-review-cron\n' >>"$FAKE_CRONTAB"
run_health --role codex || fail "crontab drift must only warn"
assert_contains "$output" 'WARN crontab   pr-review block differs from install.sh output' "drift was not reported"
assert_contains "$output" 'WARN crontab   old review entry outside the pr-review block' "old entry was not reported"
printf 'SHELL=/bin/bash\n' >"$FAKE_CRONTAB"
if run_health --role codex; then
    fail "a missing cron block must fail"
fi
assert_contains "$output" 'FAIL crontab   no pr-review block; run install.sh --role codex' "missing block was not reported"
if run_health; then
    fail "a missing role must fail"
fi
assert_contains "$output" 'cannot find the role; pass --role' "missing role was not reported"
cp "$test_dir/crontab.good" "$FAKE_CRONTAB"

# A failing install.sh --print-crontab must report FAIL crontab, not drift WARN.
git -C "$clone" remote set-url origin ssh://git@github.com/thelarklanlabs/pr-review.git
if run_health --role codex; then
    fail "a failing install.sh --print-crontab must fail"
fi
assert_contains "$output" 'FAIL crontab   install.sh --print-crontab failed' "print-crontab failure was masked"
assert_not_contains "$output" 'differs from install.sh output' "print-crontab failure was misreported as drift"
git -C "$clone" remote set-url origin https://github.com/thelarklanlabs/pr-review.git

# Tool parity checks: missing repro tools warn, missing required tools fail.
PR_REVIEW_HEALTH_REPRO_TOOLS="pytest missing-repro-tool" run_health || fail "missing reproduction tools must only warn: $output"
assert_contains "$output" 'WARN tools     missing reproduction tools: missing-repro-tool' "missing reproduction tool was not reported"
if PR_REVIEW_HEALTH_REQUIRED_TOOLS="git missing-core-tool" run_health; then
    fail "missing required tools must fail"
fi
assert_contains "$output" 'FAIL tools     missing required tools: missing-core-tool' "missing required tool was not reported"

# 10. A clone behind main and a stopped updater.
git -C "$clone" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m newer
git -C "$clone" push -q "$upstream" main
git -C "$clone" reset -q --hard HEAD~1
run_health || fail "a clone behind main must only warn"
assert_contains "$output" 'main is ' "clone behind main was not reported"
assert_contains "$output" 'WARN clone' "clone behind main must warn"
printf 'leftover\n' >"$clone/extra.txt"
if run_health; then
    fail "local changes must fail"
fi
assert_contains "$output" 'FAIL clone     has local changes' "local changes were not reported"
rm -f "$clone/extra.txt"
printf 'pr-review-update: verification failed for abc; source stays at def\n' >>"$updater_log"
if run_health; then
    fail "an updater error must fail"
fi
assert_contains "$output" 'FAIL updater   pr-review-update: verification failed' "updater error was not reported"
touch -d '3 hours ago' "$updater_log"
if run_health; then
    fail "an old updater log must fail"
fi
assert_contains "$output" 'FAIL updater   no run for 180 minutes' "stopped updater was not reported"
# A stale "updater started" line with no running updater process must fail.
printf '\n[%s] updater started\n' "$(stamp '1 minute ago')" >"$updater_log"
if run_health; then
    fail "an exited updater with only updater started must fail"
fi
assert_contains "$output" 'FAIL updater   updater exited before finishing' "zombie updater was not reported"
PR_REVIEW_HEALTH_UPDATER_ACTIVE=1 run_health || fail "an active updater run in progress must pass: $output"
assert_contains "$output" 'OK   updater   run in progress' "active updater was not reported as in progress"
printf '\n[2026-11-23T20:19:01-07:00] updater started\n[2026-11-23T20:19:03-07:00] already at verified commit abc\n' >"$updater_log"

# 11. The services role checks the config mode and the last poll of each App installation.
config_dir="$home_dir/.config/pr-review"
mkdir -p "$config_dir"
touch "$config_dir/pr-review-quorum.env" "$config_dir/thelarklanlabs.env"
chmod 600 "$config_dir/pr-review-quorum.env"
chmod 644 "$config_dir/thelarklanlabs.env"
# Each installation has its own log and status file, named after its config file.
# pr-review-quorum writes "TIME STATUS" to the status file when a poll ends.
quorum_log="$state_dir/pr-review-quorum/thelarklanlabs.log"
quorum_status="$state_dir/pr-review-quorum/thelarklanlabs.status"
user_quorum_log="$state_dir/pr-review-quorum/pr-review-quorum.log"
user_quorum_status="$state_dir/pr-review-quorum/pr-review-quorum.status"
write_poll_status() {
    printf '%s %s\n' "$(stamp now)" "$2" >"$1"
}
# The health check reads the status and log paths from the installed services crontab.
codex_crontab="$FAKE_CRONTAB"
services_crontab="$test_dir/crontab.services"
{
    printf 'SHELL=/bin/bash\n'
    bash "$clone/install.sh" --role services --print-crontab
} >"$services_crontab"
export FAKE_CRONTAB="$services_crontab"
printf 'pr-review-quorum: could not list open pull requests for a/b\n{"repository":"a/b","pull":1}\n' >"$quorum_log"
write_poll_status "$quorum_status" 0
printf '{"repository":"thelarklan/x","pull":1}\n' >"$user_quorum_log"
write_poll_status "$user_quorum_status" 0
run_health --role services --no-latest || true
assert_contains "$output" 'OK   config    pr-review-quorum.env exists with mode 600' "good config mode missing"
assert_contains "$output" 'thelarklanlabs.env has mode 644; run chmod 600 on it' "bad config mode missing"
assert_contains "$output" 'OK   quorum    thelarklanlabs: the last poll at' "a successful poll must pass"
assert_contains "$output" 'OK   quorum    pr-review-quorum: the last poll at' "the user-account poll was not checked"
assert_no_row "$output" runner "services must not check a review runner"
assert_no_row "$output" tools "services must not check bot review tools"
chmod 400 "$config_dir/thelarklanlabs.env"
run_health --role services || fail "mode 400 quorum config must pass: $output"
assert_contains "$output" 'OK   config    thelarklanlabs.env exists with mode 400' "mode 400 config was not accepted"
chmod 600 "$config_dir/thelarklanlabs.env"
run_health --role services || fail "successful polls must pass: $output"

# A poll can log errors, publish a failure result, and exit 1. The exit status decides.
printf 'pr-review-quorum: could not re-read reviews for a/b#1; publishing failure\n{"repository":"a/b","pull":1,"conclusion":"failure"}\n' \
    >>"$quorum_log"
write_poll_status "$quorum_status" 1
if run_health --role services; then
    fail "a failed poll with a result line must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: the last poll at' "failed poll was not reported"
assert_contains "$output" 'exited with status 1: pr-review-quorum: could not re-read reviews for a/b#1' \
    "failed poll status or error mismatch"
assert_contains "$output" 'OK   quorum    pr-review-quorum: the last poll at' \
    "a failed poll of one installation must not change the other"

# A poll that stops running fails, even when its last result was good.
write_poll_status "$quorum_status" 0
touch -d '1 hour ago' "$quorum_status"
if run_health --role services; then
    fail "a stopped quorum poll must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: no finished poll for 60 minutes' "stopped poll was not reported"
write_poll_status "$quorum_status" 0

# The check reads the paths that cron writes, also when XDG_STATE_HOME names another folder.
other_state="$test_dir/other-state"
mkdir -p "$other_state/pr-review-update"
cp "$updater_log" "$other_state/pr-review-update/cron.log"
write_poll_status "$quorum_status" 1
if XDG_STATE_HOME="$other_state" run_health --role services; then
    fail "a failed poll must fail with a custom XDG_STATE_HOME"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: the last poll at' "the status file that cron writes was not read"
write_poll_status "$quorum_status" 0
XDG_STATE_HOME="$other_state" run_health --role services || fail "good polls must pass with a custom XDG_STATE_HOME: $output"

# The crontab records the poll status, but no poll has finished. Allow time only after install.sh schedules it.
rm -f "$quorum_status"
quorum_scheduled="$state_dir/pr-review-quorum/thelarklanlabs.scheduled"
if run_health --role services; then
    fail "an installed poll without a status file must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: cron runs this poll, but no poll has finished' \
    "missing status file was not reported"
touch "$quorum_scheduled"
run_health --role services || fail "a poll scheduled recently must only warn: $output"
assert_contains "$output" 'WARN quorum    thelarklanlabs: scheduled recently; no poll has finished yet' \
    "a recently scheduled poll was not reported"
touch -d '1 hour ago' "$quorum_scheduled"
if run_health --role services; then
    fail "a poll scheduled long ago without a status file must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: cron runs this poll, but no poll has finished' \
    "an old schedule without a status file was not reported"
rm -f "$quorum_scheduled"

# A host with an older crontab that does not record the poll status only warns.
sed -i 's/ QUORUM_STATUS_FILE="[^"]*"//' "$services_crontab"
run_health --role services || fail "an older crontab must only warn: $output"
assert_contains "$output" 'WARN quorum    thelarklanlabs: the crontab does not record the poll status' \
    "an older crontab was not reported"
{
    printf 'SHELL=/bin/bash\n'
    bash "$clone/install.sh" --role services --print-crontab
} >"$services_crontab"
write_poll_status "$quorum_status" 0

# A job outside the managed block with the same config must not hide a failed managed poll.
cp "$services_crontab" "$test_dir/crontab.services.good"
write_poll_status "$test_dir/other.status" 0
{
    printf '* * * * * /usr/bin/env QUORUM_CONFIG_FILE="$HOME/.config/pr-review/thelarklanlabs.env" QUORUM_STATUS_FILE="%s" /opt/other/bin/pr-review-quorum"\n' \
        "$test_dir/other.status"
    cat "$test_dir/crontab.services.good"
} >"$services_crontab"
write_poll_status "$quorum_status" 1
if run_health --role services; then
    fail "a job outside the managed block hid a failed managed poll"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: the last poll at' "the managed status file was not read"
write_poll_status "$quorum_status" 0

# A config that exists but has no scheduled poll fails.
grep -vF '/bin/pr-review-quorum"' "$test_dir/crontab.services.good" >"$services_crontab"
if run_health --role services; then
    fail "an existing config without a scheduled poll must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: the crontab does not schedule this config' \
    "a missing scheduled poll was not reported"
# A quorum job that is commented out inside the managed block is not scheduled.
sed 's|^\(.*thelarklanlabs.env.*/bin/pr-review-quorum".*\)$|  # \1|' "$test_dir/crontab.services.good" >"$services_crontab"
if run_health --role services; then
    fail "a commented-out quorum job must fail"
fi
assert_contains "$output" 'FAIL quorum    thelarklanlabs: the crontab does not schedule this config' \
    "a commented-out quorum job was counted as scheduled"
cp "$test_dir/crontab.services.good" "$services_crontab"

# One missing config only warns. When no configured config exists, the check fails.
mv "$config_dir/pr-review-quorum.env" "$test_dir/pr-review-quorum.env.saved"
run_health --role services || fail "one missing config must only warn: $output"
assert_contains "$output" 'WARN config    '"$config_dir"'/pr-review-quorum.env does not exist' "missing config was not reported"
mv "$config_dir/thelarklanlabs.env" "$test_dir/thelarklanlabs.env.saved"
if run_health --role services; then
    fail "services without any quorum config must fail"
fi
assert_contains "$output" 'FAIL config    no quorum config exists' "no config was not reported"
mv "$test_dir/pr-review-quorum.env.saved" "$config_dir/pr-review-quorum.env"
mv "$test_dir/thelarklanlabs.env.saved" "$config_dir/thelarklanlabs.env"
export FAKE_CRONTAB="$codex_crontab"

# 12. scripts/check-hosts.sh runs the check through wsl.exe and lists health issues.
# Each call gets /dev/null as stdin, because the fake gh reads stdin.
touch "$runner_log"
cat >"$fake_bin/wsl.exe" <<'EOF'
#!/usr/bin/env bash
# Drop "-d DISTRO --cd / --" and run the rest here.
[[ "$1" == "-d" && "$3" == "--cd" && "$5" == "--" ]] || exit 9
printf 'distro=%s\n' "$2"
shift 5
exec "$@"
EOF
chmod +x "$fake_bin/wsl.exe"
status=0
output=$(PR_REVIEW_WSL_BIN="$fake_bin/wsl.exe" bash "$project_dir/scripts/check-hosts.sh" codex=other 2>&1 </dev/null) || status=$?
((status == 0)) || fail "check-hosts.sh must pass for a healthy host: $output"
assert_contains "$output" '== codex (WSL distribution other)' "target heading mismatch"
assert_contains "$output" 'distro=other' "the distribution name was not passed to wsl.exe"
assert_contains "$output" 'OK   github    signed in as larkbot-codex' "the host check did not run"
assert_contains "$output" 'check-hosts.sh: all hosts are healthy' "healthy summary missing"
status=0
output=$(FAKE_GH_ISSUES='#12 [bot-health] codex (larkbot-codex) review alert' PR_REVIEW_WSL_BIN="$fake_bin/wsl.exe" \
    bash "$project_dir/scripts/check-hosts.sh" codex=other 2>&1 </dev/null) || status=$?
((status == 1)) || fail "an open health issue must fail check-hosts.sh"
assert_contains "$output" 'FAIL #12 [bot-health] codex (larkbot-codex) review alert' "health issue was not listed"
# A failed issue lookup makes the check incomplete, so it must not report healthy hosts.
status=0
output=$(FAKE_GH_ISSUE_FAIL=1 PR_REVIEW_WSL_BIN="$fake_bin/wsl.exe" \
    bash "$project_dir/scripts/check-hosts.sh" codex=other 2>&1 </dev/null) || status=$?
((status == 1)) || fail "a failed issue lookup must fail check-hosts.sh: $output"
assert_contains "$output" 'FAIL cannot list issues in thelarklanlabs/pr-review, so the check is incomplete' \
    "failed issue lookup was not reported"
assert_not_contains "$output" 'all hosts are healthy' "a failed issue lookup reported healthy hosts"
if bash "$project_dir/scripts/check-hosts.sh" nobody >/dev/null 2>&1; then
    fail "an unknown role must fail"
fi

# 13. scripts/check-hosts.sh defaults to SSH with Proxmox hostnames and bounded options.
cat >"$fake_bin/ssh" <<'EOF'
#!/usr/bin/env bash
# Expect: -o BatchMode=yes -o ConnectTimeout=15 -- HOST REMOTE_CMD
[[ "$1" == "-o" && "$2" == "BatchMode=yes" && "$3" == "-o" && "$4" == "ConnectTimeout=15" && "$5" == "--" ]] || {
    printf 'unexpected ssh args: %s\n' "$*" >&2
    exit 9
}
host="$6"
remote_cmd="$7"
printf 'ssh_host=%s\n' "$host"
printf 'ssh_cmd=%s\n' "$remote_cmd"
exec bash -c "$remote_cmd"
EOF
chmod +x "$fake_bin/ssh"
status=0
output=$(PR_REVIEW_SSH_BIN="$fake_bin/ssh" bash "$project_dir/scripts/check-hosts.sh" codex 2>&1 </dev/null) || status=$?
((status == 0)) || fail "check-hosts.sh over SSH must pass for a healthy host: $output"
assert_contains "$output" '== codex (SSH host garage-pr-codex)' "default Proxmox SSH heading mismatch"
assert_contains "$output" 'ssh_host=garage-pr-codex' "default Proxmox SSH host was not used"
assert_contains "$output" 'ssh_cmd=bash -s -- --role codex' "SSH remote command mismatch"
assert_contains "$output" 'OK   github    signed in as larkbot-codex' "SSH host health check did not run"
assert_contains "$output" 'check-hosts.sh: all hosts are healthy' "SSH healthy summary missing"

status=0
output=$(PR_REVIEW_SSH_BIN="$fake_bin/ssh" bash "$project_dir/scripts/check-hosts.sh" --transport ssh --no-latest codex=custom-host 2>&1 </dev/null) || status=$?
((status == 0)) || fail "check-hosts.sh with explicit SSH host override must pass: $output"
assert_contains "$output" '== codex (SSH host custom-host)' "explicit SSH host heading mismatch"
assert_contains "$output" 'ssh_host=custom-host' "explicit SSH host was not passed"
assert_contains "$output" 'ssh_cmd=bash -s -- --role codex --no-latest' "SSH remote command did not forward --no-latest"

status=0
output=$(PR_REVIEW_HOST_TRANSPORT=wsl PR_REVIEW_WSL_BIN="$fake_bin/wsl.exe" bash "$project_dir/scripts/check-hosts.sh" codex 2>&1 </dev/null) || status=$?
((status == 0)) || fail "PR_REVIEW_HOST_TRANSPORT=wsl must pass: $output"
assert_contains "$output" '== codex (WSL distribution codex)' "WSL default distro heading mismatch"
assert_contains "$output" 'distro=codex' "WSL default distro was not passed"

if bash "$project_dir/scripts/check-hosts.sh" --transport bogus codex >/dev/null 2>&1; then
    fail "an invalid --transport value must fail"
fi

# 14. Optional live ruleset drift check (--check-ruleset / PR_REVIEW_HEALTH_RULESET_REPOS).
valid_ruleset_live='{"id":55,"name":"main protection","target":"branch","enforcement":"active","bypass_actors":[],"conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[{"type":"deletion"},{"type":"non_fast_forward"},{"type":"pull_request","parameters":{"allowed_merge_methods":["squash"],"dismiss_stale_reviews_on_push":true,"require_code_owner_review":false,"require_last_push_approval":true,"required_approving_review_count":2,"required_review_thread_resolution":true,"automatic_copilot_code_review_enabled":false}},{"type":"required_status_checks","parameters":{"do_not_enforce_on_create":false,"strict_required_status_checks_policy":true,"required_status_checks":[{"context":"bot-review-quorum","integration_id":5877283},{"context":"verify","integration_id":15368}]}}]}'

FAKE_GH_RULESET_LIVE="$valid_ruleset_live" run_health --check-ruleset thelarklanlabs/pr-review:5877283 ||
    fail "matching ruleset must pass: $output"
assert_contains "$output" 'OK   ruleset   thelarklanlabs/pr-review: main protection matches template (app 5877283)' \
    "matching ruleset was not reported OK"

FAKE_GH_RULESET_LIVE="$valid_ruleset_live" PR_REVIEW_HEALTH_RULESET_REPOS="thelarklanlabs/pr-review" run_health ||
    fail "PR_REVIEW_HEALTH_RULESET_REPOS must pass when ruleset matches: $output"
assert_contains "$output" 'OK   ruleset   thelarklanlabs/pr-review: main protection matches template' \
    "env ruleset check was not reported OK"

drift_enforcement=$(jq -c '.enforcement = "disabled"' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_enforcement" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "disabled ruleset must fail"
fi
assert_contains "$output" 'FAIL ruleset   thelarklanlabs/pr-review:' "disabled ruleset did not fail"
assert_contains "$output" 'enforcement is disabled' "disabled enforcement reason missing"

drift_bypass=$(jq -c '.bypass_actors = [{"actor_id":1,"actor_type":"RepositoryRole"}]' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_bypass" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "non-empty bypass_actors must fail"
fi
assert_contains "$output" 'bypass_actors' "bypass_actors drift reason missing"

hidden_bypass=$(jq -c 'del(.bypass_actors)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$hidden_bypass" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "missing bypass_actors field must fail closed instead of passing"
fi
assert_contains "$output" 'bypass_actors not visible to this gh account (needs admin)' "hidden bypass_actors reason missing"

drift_pr=$(jq -c '.rules |= map(if .type == "pull_request" then .parameters.required_approving_review_count = 1 else . end)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_pr" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "drifted pull_request parameter must fail"
fi
assert_contains "$output" 'pull_request.required_approving_review_count' "pull_request drift reason missing"

drift_app=$(jq -c '.rules |= map(if .type == "required_status_checks" then .parameters.required_status_checks[0].integration_id = 4752010 else . end)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_app" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "wrong bot-review-quorum App ID must fail"
fi
assert_contains "$output" 'bot-review-quorum integration_id is 4752010, expected 5877283' "wrong App ID reason missing"

drift_missing_check=$(jq -c '.rules |= map(if .type == "required_status_checks" then .parameters.required_status_checks = [{"context":"verify","integration_id":15368}] else . end)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_missing_check" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "missing bot-review-quorum required check must fail"
fi
assert_contains "$output" 'missing required check bot-review-quorum' "missing quorum check reason missing"

drift_target=$(jq -c '.target = "tag"' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_target" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "wrong ruleset target must fail"
fi
assert_contains "$output" 'target is tag, expected branch' "wrong ruleset target reason missing"

drift_include=$(jq -c '.conditions.ref_name.include = ["refs/heads/develop"]' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_include" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "retargeted branch include condition must fail"
fi
assert_contains "$output" 'conditions.ref_name' "branch include drift reason missing"

drift_exclude=$(jq -c '.conditions.ref_name.exclude = ["~DEFAULT_BRANCH"]' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_exclude" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "drifted branch exclude condition must fail"
fi
assert_contains "$output" 'conditions.ref_name' "branch exclude drift reason missing"

drift_no_deletion=$(jq -c '.rules |= map(select(.type != "deletion"))' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_no_deletion" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "missing deletion rule must fail"
fi
assert_contains "$output" 'missing deletion rule' "missing deletion rule reason missing"

drift_no_nff=$(jq -c '.rules |= map(select(.type != "non_fast_forward"))' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_no_nff" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "missing non_fast_forward rule must fail"
fi
assert_contains "$output" 'missing non_fast_forward rule' "missing non_fast_forward rule reason missing"

drift_strict=$(jq -c '.rules |= map(if .type == "required_status_checks" then .parameters.strict_required_status_checks_policy = false else . end)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_strict" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "relaxed strict_required_status_checks_policy must fail"
fi
assert_contains "$output" 'required_status_checks.strict_required_status_checks_policy' "strict status-check drift reason missing"

drift_create=$(jq -c '.rules |= map(if .type == "required_status_checks" then .parameters.do_not_enforce_on_create = true else . end)' <<<"$valid_ruleset_live")
if FAKE_GH_RULESET_LIVE="$drift_create" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "drifted do_not_enforce_on_create must fail"
fi
assert_contains "$output" 'required_status_checks.do_not_enforce_on_create' "do_not_enforce_on_create drift reason missing"

if FAKE_GH_RULESET_LIST='[]' FAKE_GH_RULESET_LIVE="$valid_ruleset_live" run_health --check-ruleset thelarklanlabs/pr-review:5877283; then
    fail "missing main protection ruleset must fail"
fi
assert_contains "$output" 'ruleset "main protection" not found' "missing ruleset reason missing"

status=0
output=$(FAKE_GH_RULESET_LIVE="$valid_ruleset_live" PR_REVIEW_SSH_BIN="$fake_bin/ssh" \
    bash "$project_dir/scripts/check-hosts.sh" --check-ruleset thelarklanlabs/pr-review:5877283 codex 2>&1 </dev/null) || status=$?
((status == 0)) || fail "check-hosts.sh --check-ruleset must pass: $output"
assert_contains "$output" 'ssh_cmd=bash -s -- --role codex --check-ruleset thelarklanlabs/pr-review:5877283' \
    "check-hosts.sh did not forward --check-ruleset"
assert_contains "$output" 'OK   ruleset   thelarklanlabs/pr-review: main protection matches template (app 5877283)' \
    "check-hosts.sh did not run ruleset check"

# 15. Sandbox check reports WARN when unconfigured (--check-sandbox), OK when provisioned, FAIL when enabled in crontab but missing host setup.
run_health --check-sandbox || fail "--check-sandbox on unconfigured host must only warn: $output"
assert_contains "$output" 'WARN sandbox   ' "unconfigured host did not warn on --check-sandbox"

sb_bin="$test_dir/sb-health-bin"
mkdir -p "$sb_bin"
cat >"$sb_bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" && "${2:-}" == "pr-review-sandbox" ]]; then
    printf '998\n'
    exit 0
fi
if [[ "${1:-}" == "-u" && "${2:-}" == "pr-review-proxy" ]]; then
    printf '997\n'
    exit 0
fi
exec /usr/bin/id "$@"
EOF
cat >"$sb_bin/nft" <<'EOF'
#!/usr/bin/env bash
if [[ "${FAKE_NFT_ACTIVE:-1}" == "1" ]]; then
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
fi
exit 1
EOF
chmod +x "$sb_bin"/*

sb_sudoers="$test_dir/health-sudoers"
printf 'codex ALL=(pr-review-sandbox) NOPASSWD: /home/codex/projects/repos/pr-review/bin/pr-review-sandbox-run\n' >"$sb_sudoers"
chmod 0440 "$sb_sudoers"

cp -- "$clone/hosts/codex.env" "$test_dir/codex.env.saved"
cp -- "$FAKE_CRONTAB" "$test_dir/crontab.sb.saved"
printf '\nPR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_SANDBOX_USER=pr-review-sandbox\n' >>"$clone/hosts/codex.env"

# Configured in hosts/codex.env but not yet installed in crontab -> WARN sandbox.
git -C "$clone" -c user.name=test -c user.email=test@example.invalid commit -q -am "enable sandbox in fixture"
git -C "$clone" push --force -q "$upstream" main
PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="" PR_REVIEW_SANDBOX_SUDOERS_FILE="$sb_sudoers" run_health ||
    fail "sandbox in env but not yet in crontab must only warn: $output"
assert_contains "$output" 'WARN sandbox   ' "env-only sandbox did not warn"

# Enabled in crontab + provisioned host (direct setup-sandbox.sh --check fallback) -> OK sandbox.
{
    printf 'SHELL=/bin/bash\n'
    bash "$clone/install.sh" --role codex --print-crontab
} >"$FAKE_CRONTAB"
PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="" PR_REVIEW_SANDBOX_SUDOERS_FILE="$sb_sudoers" run_health ||
    fail "provisioned sandbox host must pass: $output"
assert_contains "$output" 'OK   sandbox   ' "provisioned sandbox did not report OK"

# Root-owned verifier path via sudo -n: OK, FAIL (identity drift), FAIL (verifier failure), and FAIL (sudo denied).
fake_check_bin="$test_dir/pr-review-sandbox-check"
cat >"$fake_check_bin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cur_bot_name=$(id -un)
cur_bot_uid=$(id -u)
fake_sudo_bin="$test_dir/fake-sudo"
cat >"$fake_sudo_bin" <<EOF
#!/usr/bin/env bash
case "\${FAKE_SUDO_VERIFIER_MODE:-ok}" in
    ok)
        printf 'OK   identity  bot=${cur_bot_name}:${cur_bot_uid} sandbox=pr-review-sandbox:998 proxy=pr-review-proxy:997\n'
        printf 'OK   firewall  nftables active\n'
        exit 0
        ;;
    drift)
        printf 'OK   identity  bot=${cur_bot_name}:${cur_bot_uid} sandbox=pr-review-sandbox:9980 proxy=pr-review-proxy:997\n'
        printf 'OK   firewall  nftables active\n'
        exit 0
        ;;
    fail)
        printf 'FAIL firewall  effective dual-stack rule missing\n'
        exit 1
        ;;
    denied)
        printf 'sudo: a password is required\n' >&2
        exit 1
        ;;
esac
EOF
chmod +x "$fake_check_bin" "$fake_sudo_bin"

PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="$fake_check_bin" PR_REVIEW_SUDO_BIN="$fake_sudo_bin" FAKE_SUDO_VERIFIER_MODE=ok run_health ||
    fail "root sandbox verifier OK must pass health check: $output"
assert_contains "$output" 'OK   sandbox   verified via' "root verifier OK message missing"

if PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="$fake_check_bin" PR_REVIEW_SUDO_BIN="$fake_sudo_bin" FAKE_SUDO_VERIFIER_MODE=drift run_health; then
    fail "root sandbox verifier identity drift must fail health check"
fi
assert_contains "$output" 'identity mismatch' "root verifier identity drift diagnostic missing"

if PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="$fake_check_bin" PR_REVIEW_SUDO_BIN="$fake_sudo_bin" FAKE_SUDO_VERIFIER_MODE=fail run_health; then
    fail "root sandbox verifier FAIL must fail health check"
fi
assert_contains "$output" 'effective dual-stack rule missing' "root verifier failure details missing"

if PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="$fake_check_bin" PR_REVIEW_SUDO_BIN="$fake_sudo_bin" FAKE_SUDO_VERIFIER_MODE=denied run_health; then
    fail "sudo permission denied on root sandbox verifier must fail health check"
fi
assert_contains "$output" 'cannot run root sandbox verifier' "sudo permission denied diagnostic missing"

# Enabled in crontab + missing firewall rule -> FAIL sandbox.
if PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="" FAKE_NFT_ACTIVE=0 PR_REVIEW_SANDBOX_SUDOERS_FILE="$sb_sudoers" run_health; then
    fail "missing sandbox firewall rule must fail health check"
fi
assert_contains "$output" 'FAIL sandbox   ' "missing firewall rule did not report FAIL sandbox"

# Enabled in crontab + missing sudoers -> FAIL sandbox.
if PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="" PR_REVIEW_SANDBOX_SUDOERS_FILE="$test_dir/nonexistent-sudoers" run_health; then
    fail "missing sandbox sudoers must fail health check"
fi
assert_contains "$output" 'FAIL sandbox   ' "missing sudoers did not report FAIL sandbox"

cp -- "$test_dir/codex.env.saved" "$clone/hosts/codex.env"
cp -- "$test_dir/crontab.sb.saved" "$FAKE_CRONTAB"
git -C "$clone" -c user.name=test -c user.email=test@example.invalid commit -q -am "restore codex.env fixture"
git -C "$clone" push --force -q "$upstream" main

# Sandbox enabled via untracked ~/.config/pr-review/host.env keeps clone clean and passes clone/crontab/sandbox.
mkdir -p "$home_dir/.config/pr-review"
cat >"$home_dir/.config/pr-review/host.env" <<'EOF'
PR_REVIEW_WRAPPER_SUBMIT=1
PR_REVIEW_SANDBOX_USER=pr-review-sandbox
EOF
chmod 0600 "$home_dir/.config/pr-review/host.env"
{
    printf 'SHELL=/bin/bash\n'
    HOME="$home_dir" bash "$clone/install.sh" --role codex --print-crontab
} >"$FAKE_CRONTAB"
PATH="$sb_bin:$PATH" PR_REVIEW_SANDBOX_CHECK_BIN="" PR_REVIEW_SANDBOX_SUDOERS_FILE="$sb_sudoers" run_health ||
    fail "sandbox via ~/.config/pr-review/host.env must pass with clean clone: $output"
assert_contains "$output" 'OK   clone     ' "host.env override dirtied clone check"
assert_contains "$output" 'OK   crontab   ' "host.env override failed crontab match"
assert_contains "$output" 'OK   sandbox   ' "host.env override failed sandbox check"
rm -f -- "$home_dir/.config/pr-review/host.env"
cp -- "$test_dir/crontab.sb.saved" "$FAKE_CRONTAB"

# ==============================================================================
# Shepherd role health checks (default repo_dir, auto-detect, config, sandbox,
# preflight freshness/states, stale locks, and check-hosts.sh shepherd -> garage-t3).
# ==============================================================================
sh_home="$test_dir/shepherd-home"
sh_state="$sh_home/.local/state"
sh_repo="$sh_home/.local/share/pr-shepherd/repo"
mkdir -p "$sh_home/.config/pr-shepherd" "$sh_state/pr-review-update" "$sh_state/pr-shepherd/locks"
git clone -q -b main "$upstream" "$sh_repo"
git -C "$sh_repo" remote set-url origin https://github.com/thelarklanlabs/pr-review.git

sh_cfg="$sh_home/.config/pr-shepherd/shepherd.env"
printf 'PR_SHEPHERD_HOME_OVEN_PROBE_CMD=""\n' >"$sh_cfg"
chmod 0600 "$sh_cfg"

mkdir -p "$sh_home/.local/bin"
cat >"$sh_home/.local/bin/t3" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${FAKE_T3_MODE:-ok}" == "fail" ]]; then
    printf 't3 server unreachable\n' >&2
    exit 1
fi
if [[ -n "${FAKE_T3_EXPECT_PROJECT:-}" ]]; then
    got_proj=""
    while (($# > 0)); do
        if [[ "$1" == "--project" ]]; then
            got_proj="${2:-}"
            shift 2
        else
            shift
        fi
    done
    if [[ "$got_proj" != "$FAKE_T3_EXPECT_PROJECT" ]]; then
        printf 'project not found: %s (expected %s)\n' "$got_proj" "$FAKE_T3_EXPECT_PROJECT" >&2
        exit 1
    fi
fi
printf '[]\n'
EOF
chmod +x "$sh_home/.local/bin/t3"

sh_crontab="$test_dir/shepherd-crontab.txt"
{
    printf 'SHELL=/bin/bash\n'
    HOME="$sh_home" bash "$sh_repo/install.sh" --role shepherd --print-crontab
} >"$sh_crontab"

printf '\n[2026-12-20T14:19:01-07:00] updater started\n[2026-12-20T14:19:03-07:00] already at verified commit abc\n' >"$sh_state/pr-review-update/cron.log"
sh_now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf 'ts=%s state=OK checked=2 triggered=0 resolved_threads=0 daily_ticks=1\n' "$sh_now_iso" >"$sh_state/pr-shepherd/preflight.status"

run_shepherd_health() {
    local status=0
    output=$(env -u PR_REVIEW_HEALTH_REPO \
        HOME="$sh_home" \
        XDG_STATE_HOME="$sh_state" \
        PATH="$sb_bin:$fake_bin:/usr/bin:/bin" \
        FAKE_CRONTAB="${SH_CRONTAB:-$sh_crontab}" \
        FAKE_GH_LOGIN="${SH_GH_LOGIN:-thelarklan}" \
        PR_REVIEW_HEALTH_UPSTREAM="$upstream" \
        PR_REVIEW_SANDBOX_CHECK_BIN="${SH_CHECK_BIN-$fake_check_bin}" \
        PR_REVIEW_SUDO_BIN="$fake_sudo_bin" \
        FAKE_SUDO_VERIFIER_MODE="${SH_VERIFIER_MODE:-ok}" \
        bash "$sh_repo/bin/pr-review-health" "$@" 2>&1) || status=$?
    return "$status"
}

# Healthy shepherd host passes using default ~/.local/share/pr-shepherd/repo and role auto-detection.
run_shepherd_health || fail "healthy shepherd host must pass (auto-detected role): $output"
assert_contains "$output" 'pr-review-health: shepherd as' "shepherd role not auto-detected"
assert_contains "$output" 'OK   clone     at' "shepherd default repo_dir clone check failed"
assert_contains "$output" 'OK   crontab   pr-review block matches install.sh --role shepherd' "shepherd crontab mismatch"
assert_contains "$output" 'OK   github    signed in as thelarklan' "shepherd github check failed"
assert_contains "$output" 'OK   config    shepherd.env exists with mode 600' "shepherd config check failed"
assert_contains "$output" 'OK   t3        t3 server reachable' "shepherd t3 check failed"
assert_contains "$output" 'OK   sandbox   verified via' "shepherd unconditional sandbox check failed"
assert_contains "$output" 'OK   preflight state=OK' "shepherd preflight OK check failed"
assert_contains "$output" 'OK   locks     no stale locks' "shepherd locks check failed"
assert_not_contains "$output" 'WARN' "healthy shepherd host had unexpected warning"

# Unreachable T3 server -> FAIL.
if FAKE_T3_MODE=fail run_shepherd_health --role shepherd; then
    fail "unreachable t3 server must fail shepherd health check"
fi
assert_contains "$output" 'FAIL t3        t3 thread list failed' "shepherd t3 failure diagnostic missing"

# Custom PR_SHEPHERD_T3_PROJECT in shepherd.env overrides hosts/shepherd.env default.
printf 'PR_SHEPHERD_HOME_OVEN_PROBE_CMD=""\nPR_SHEPHERD_T3_PROJECT="$HOME/custom-projects"\n' >"$sh_cfg"
chmod 0600 "$sh_cfg"
FAKE_T3_EXPECT_PROJECT="$sh_home/custom-projects" run_shepherd_health --role shepherd ||
    fail "shepherd health must honor PR_SHEPHERD_T3_PROJECT from shepherd.env: $output"
assert_contains "$output" "OK   t3        t3 server reachable ($sh_home/custom-projects)" "shepherd health did not use shepherd.env PR_SHEPHERD_T3_PROJECT"

# Explicit empty PR_SHEPHERD_T3_PROJECT in shepherd.env -> FAIL t3.
printf 'PR_SHEPHERD_T3_PROJECT=""\n' >"$sh_cfg"
chmod 0600 "$sh_cfg"
if run_shepherd_health --role shepherd; then
    fail "empty PR_SHEPHERD_T3_PROJECT in shepherd.env must fail shepherd health check"
fi
assert_contains "$output" 'FAIL t3        PR_SHEPHERD_T3_PROJECT is empty' "empty PR_SHEPHERD_T3_PROJECT diagnostic missing"
printf 'PR_SHEPHERD_HOME_OVEN_PROBE_CMD=""\n' >"$sh_cfg"
chmod 0600 "$sh_cfg"

# RATE_LIMITED preflight -> WARN (exits 0).
printf 'ts=%s state=RATE_LIMITED checked=2 triggered=0 resolved_threads=0 daily_ticks=40\n' "$sh_now_iso" >"$sh_state/pr-shepherd/preflight.status"
run_shepherd_health --role shepherd || fail "RATE_LIMITED must warn, not fail: $output"
assert_contains "$output" 'WARN preflight state=RATE_LIMITED' "RATE_LIMITED warning missing"

# Wrong gh login -> FAIL.
printf 'ts=%s state=OK checked=2 triggered=0 resolved_threads=0 daily_ticks=1\n' "$sh_now_iso" >"$sh_state/pr-shepherd/preflight.status"
if SH_GH_LOGIN=larkbot-codex run_shepherd_health --role shepherd; then
    fail "wrong gh login for shepherd must fail"
fi
assert_contains "$output" 'FAIL github    signed in as larkbot-codex, expected thelarklan' "wrong shepherd gh login diagnostic missing"

# Permissive config (644) -> FAIL; missing config -> FAIL.
chmod 0644 "$sh_cfg"
if run_shepherd_health --role shepherd; then
    fail "permissive shepherd.env (644) must fail"
fi
assert_contains "$output" 'FAIL config    ' "permissive shepherd.env diagnostic missing"
mv "$sh_cfg" "${sh_cfg}.bak"
if run_shepherd_health --role shepherd; then
    fail "missing shepherd.env must fail"
fi
assert_contains "$output" 'FAIL config    missing regular shepherd config file' "missing shepherd.env diagnostic missing"
mv "${sh_cfg}.bak" "$sh_cfg"
chmod 0600 "$sh_cfg"

# Sandbox verifier failure -> FAIL (unconditional even though crontab has no PR_REVIEW_SANDBOX_USER).
if SH_VERIFIER_MODE=fail run_shepherd_health --role shepherd; then
    fail "failed sandbox verifier must fail shepherd health check"
fi
assert_contains "$output" 'FAIL sandbox   ' "shepherd sandbox failure diagnostic missing"

# Stale preflight (>15m) -> FAIL.
stale_iso=$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
printf 'ts=%s state=OK checked=2 triggered=0 resolved_threads=0 daily_ticks=1\n' "$stale_iso" >"$sh_state/pr-shepherd/preflight.status"
if run_shepherd_health --role shepherd; then
    fail "stale preflight status (>15m) must fail"
fi
assert_contains "$output" 'FAIL preflight stale preflight status' "stale preflight diagnostic missing"
printf 'ts=%s state=OK checked=2 triggered=0 resolved_threads=0 daily_ticks=1\n' "$sh_now_iso" >"$sh_state/pr-shepherd/preflight.status"

# Stale lock (>60m) -> WARN (exits 0).
mkdir -p "$sh_state/pr-shepherd/locks/thelarklanlabs__pr-review__50.lock.d"
old_lock_iso=$(date -u -d '90 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
printf '{"tick_id":"t1","started_at":"%s","ttl_seconds":2700}\n' "$old_lock_iso" >"$sh_state/pr-shepherd/locks/thelarklanlabs__pr-review__50.lock.d/meta.json"
run_shepherd_health --role shepherd || fail "stale lock should warn, not fail: $output"
assert_contains "$output" 'WARN locks     stale lock(s) older than 60m: thelarklanlabs__pr-review__50.lock.d' "stale lock warning missing"

# Shepherd preflight/locks ignore XDG_STATE_HOME and read $HOME/.local/state/pr-shepherd (matching preflight).
sh_other_xdg="$test_dir/shepherd-other-xdg"
mkdir -p "$sh_other_xdg/pr-review-update"
cp "$sh_state/pr-review-update/cron.log" "$sh_other_xdg/pr-review-update/cron.log"
output=$(env -u PR_REVIEW_HEALTH_REPO \
    HOME="$sh_home" \
    XDG_STATE_HOME="$sh_other_xdg" \
    PATH="$sb_bin:$fake_bin:/usr/bin:/bin" \
    FAKE_CRONTAB="$sh_crontab" \
    FAKE_GH_LOGIN=thelarklan \
    PR_REVIEW_HEALTH_UPSTREAM="$upstream" \
    PR_REVIEW_SANDBOX_CHECK_BIN="$fake_check_bin" \
    PR_REVIEW_SUDO_BIN="$fake_sudo_bin" \
    FAKE_SUDO_VERIFIER_MODE=ok \
    bash "$sh_repo/bin/pr-review-health" --role shepherd 2>&1) || fail "shepherd health with alternate XDG_STATE_HOME must still read default preflight state: $output"
assert_contains "$output" 'OK   preflight state=OK' "shepherd preflight followed XDG_STATE_HOME instead of PR_SHEPHERD_STATE_DIR"
assert_contains "$output" 'WARN locks     stale lock(s) older than 60m: thelarklanlabs__pr-review__50.lock.d' "shepherd locks missed stale lock under alternate XDG_STATE_HOME"
rm -rf "$sh_state/pr-shepherd/locks/thelarklanlabs__pr-review__50.lock.d"

# Explicit PR_REVIEW_HOST_OVERRIDE_FILE with alternate PR_SHEPHERD_CONFIG_FILE is honored by both crontab and config checks.
sh_alt_cfg="$sh_home/.config/pr-shepherd/alt-shepherd.env"
printf 'PR_SHEPHERD_HOME_OVEN_PROBE_CMD=""\n' >"$sh_alt_cfg"
chmod 0644 "$sh_alt_cfg"
sh_override_file="$test_dir/shepherd-health-override.env"
printf 'PR_SHEPHERD_CONFIG_FILE="%s"\n' "$sh_alt_cfg" >"$sh_override_file"
chmod 0600 "$sh_override_file"
sh_alt_crontab="$test_dir/shepherd-alt-crontab.txt"
{
    printf 'SHELL=/bin/bash\n'
    HOME="$sh_home" PR_REVIEW_HOST_OVERRIDE_FILE="$sh_override_file" bash "$sh_repo/install.sh" --role shepherd --print-crontab
} >"$sh_alt_crontab"
if SH_CRONTAB="$sh_alt_crontab" PR_REVIEW_HOST_OVERRIDE_FILE="$sh_override_file" \
    run_shepherd_health --role shepherd; then
    fail "permissive alternate PR_SHEPHERD_CONFIG_FILE via override must fail config check"
fi
assert_contains "$output" 'FAIL config    '"$sh_alt_cfg"' has mode 644' "health check did not inspect overridden PR_SHEPHERD_CONFIG_FILE"
chmod 0600 "$sh_alt_cfg"
SH_CRONTAB="$sh_alt_crontab" PR_REVIEW_HOST_OVERRIDE_FILE="$sh_override_file" \
    run_shepherd_health --role shepherd || fail "valid alternate PR_SHEPHERD_CONFIG_FILE via override must pass: $output"
assert_contains "$output" 'OK   crontab   pr-review block matches install.sh --role shepherd' "overridden shepherd crontab did not match"
assert_contains "$output" 'OK   config    alt-shepherd.env exists with mode 600' "overridden shepherd config did not report OK"

# scripts/check-hosts.sh maps explicit shepherd target to SSH host garage-t3 (not in default targets).
ssh_log="$test_dir/check-hosts-ssh.log"
fake_ssh="$test_dir/fake-ssh"
cat >"$fake_ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ssh_log"
cat >/dev/null
exit 0
EOF
chmod +x "$fake_ssh"
: >"$ssh_log"
FAKE_GH_ISSUES="" PR_REVIEW_SSH_BIN="$fake_ssh" bash "$project_dir/scripts/check-hosts.sh" </dev/null >/dev/null
assert_not_contains "$(<"$ssh_log")" "garage-t3" "shepherd must not be in default check-hosts.sh targets"
: >"$ssh_log"
FAKE_GH_ISSUES="" PR_REVIEW_SSH_BIN="$fake_ssh" bash "$project_dir/scripts/check-hosts.sh" shepherd </dev/null >/dev/null
assert_contains "$(<"$ssh_log")" "garage-t3 bash -s -- --role shepherd" "check-hosts.sh shepherd did not route to garage-t3"

printf 'pr_review_health_test.sh: all tests passed\n'
