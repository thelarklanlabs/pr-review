#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

unset PR_REVIEW_UPDATE_UPSTREAM PR_REVIEW_UPDATE_REMOTE PR_REVIEW_UPDATE_BRANCH \
    PR_REVIEW_UPDATE_SOURCE PR_REVIEW_ROLE PR_REVIEW_UPDATE_LOCK \
    PR_REVIEW_UPDATE_LOG PR_REVIEW_UPDATE_DEPLOYED_STATE PR_REVIEW_UPDATE_LOCK_WAIT \
    PR_REVIEW_NETWORK_TIMEOUT XDG_STATE_HOME XDG_CACHE_HOME \
    UPDATE_TRACE UPDATE_VERIFY_FAIL UPDATE_PRECHECK_FAIL UPDATE_INSTALL_FAIL

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

home_dir="$test_dir/home"
state_dir="$test_dir/state"
cache_dir="$test_dir/cache"
source_dir="$test_dir/source"
upstream_work="$test_dir/upstream-work"
upstream_repo="$test_dir/upstream.git"
trace_file="$test_dir/trace"
verify_fail="$test_dir/verify-fail"
precheck_fail="$test_dir/precheck-fail"
install_fail="$test_dir/install-fail"
mkdir -p "$home_dir" "$upstream_work/scripts" "$upstream_work/bin"

cp "$project_dir/bin/pr-review-update" "$upstream_work/bin/pr-review-update"
cat >"$upstream_work/scripts/verify.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ ! -e "$UPDATE_VERIFY_FAIL" ]] || exit 42
if [[ -n "${PR_REVIEW_ROLE:-}" || -n "${PR_REVIEW_UPDATE_SOURCE:-}" || -n "${PR_SHEPHERD_TEST_LEAK:-}" ]]; then
    printf 'leaked env: role=%s source=%s shepherd=%s\n' \
        "${PR_REVIEW_ROLE:-}" "${PR_REVIEW_UPDATE_SOURCE:-}" "${PR_SHEPHERD_TEST_LEAK:-}" >&2
    exit 43
fi
printf 'verify\n' >>"$UPDATE_TRACE"
EOF
cat >"$upstream_work/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"--print-crontab"* ]]; then
    [[ ! -e "${UPDATE_PRECHECK_FAIL:-}" ]] || exit 44
    printf 'precheck:%s\n' "$*" >>"$UPDATE_TRACE"
    exit 0
fi
[[ ! -e "${UPDATE_INSTALL_FAIL:-}" ]] || exit 45
printf 'install:%s\n' "$*" >>"$UPDATE_TRACE"
EOF
chmod 0755 "$upstream_work/scripts/verify.sh" "$upstream_work/install.sh" \
    "$upstream_work/bin/pr-review-update"

git -C "$upstream_work" init --initial-branch=main >/dev/null
git -C "$upstream_work" config user.name updater-test
git -C "$upstream_work" config user.email updater-test@example.com
git -C "$upstream_work" add .
git -C "$upstream_work" commit -m initial >/dev/null
initial_commit=$(git -C "$upstream_work" rev-parse HEAD)
git clone --bare "$upstream_work" "$upstream_repo" >/dev/null
git -C "$upstream_work" remote add publish "$upstream_repo"

lock_wait_seconds=10
update_locks="$cache_dir/pr-review/cron.lock"

run_update() {
    PR_REVIEW_UPDATE_LOCK_WAIT="$lock_wait_seconds" \
    PR_REVIEW_UPDATE_LOCK="$update_locks" \
    HOME="$home_dir" \
    XDG_STATE_HOME="$state_dir" \
    XDG_CACHE_HOME="$cache_dir" \
    PR_REVIEW_ROLE=codex \
    PR_REVIEW_UPDATE_SOURCE="$source_dir" \
    PR_REVIEW_UPDATE_UPSTREAM="$upstream_repo" \
    PR_REVIEW_UPDATE_BRANCH=main \
    UPDATE_TRACE="$trace_file" \
    UPDATE_VERIFY_FAIL="$verify_fail" \
    UPDATE_PRECHECK_FAIL="$precheck_fail" \
    UPDATE_INSTALL_FAIL="$install_fail" \
        "$project_dir/bin/pr-review-update"
}

timeout_status=0
PR_REVIEW_NETWORK_TIMEOUT=0s run_update 2>/dev/null || timeout_status=$?
((timeout_status == 2)) || fail "invalid PR_REVIEW_NETWORK_TIMEOUT=0s must exit 2, got $timeout_status"

run_update
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$initial_commit" ]] || \
    fail "initial clone did not select canonical main"
[[ "$(cat "$state_dir/pr-review-update/deployed")" == "$initial_commit" ]] || \
    fail "deployed state did not record the verified commit"
[[ "$(grep -Fc verify "$trace_file")" == 1 ]] || fail "verification did not run"
[[ "$(grep -Fc 'precheck:--role codex --print-crontab' "$trace_file")" == 1 ]] || fail "crontab pre-check did not run"
[[ "$(grep -Fc 'install:--role codex' "$trace_file")" == 1 ]] || fail "role installer did not run"

run_update
[[ "$(grep -Fc verify "$trace_file")" == 1 ]] || fail "already-deployed commit ran redundant verification"
grep -Fq "already at verified commit $initial_commit" "$state_dir/pr-review-update/cron.log" || \
    fail "already-deployed skip was not logged"

lock_file="$cache_dir/pr-review/cron.lock"
exec 9>"$lock_file"
flock -n 9 || fail "test could not acquire the shared lock"
lock_wait_seconds=0
run_update
lock_wait_seconds=10
flock -u 9
exec 9>&-
[[ "$(grep -Fc verify "$trace_file")" == 1 ]] || fail "busy updater ran verification"

# services runs one quorum job per App, each with its own lock. The updater must hold all of them.
# Hold only the second lock: the updater must still skip.
second_lock="$cache_dir/pr review quorum/second.lock"
mkdir -p "$(dirname "$second_lock")"
update_locks="$lock_file:$second_lock"
exec 8>"$second_lock"
flock -n 8 || fail "test could not acquire the second lock"
lock_wait_seconds=0
skipped_before=$(grep -Fc "$second_lock is busy" "$state_dir/pr-review-update/cron.log" || true)
run_update
lock_wait_seconds=10
flock -u 8
exec 8>&-
[[ "$(grep -Fc "$second_lock is busy" "$state_dir/pr-review-update/cron.log")" == $((skipped_before + 1)) ]] ||
    fail "updater ignored a busy evaluator lock"
[[ "$(grep -Fc verify "$trace_file")" == 1 ]] || fail "updater ran while an evaluator lock was held"
# With both locks free, a lock path with a space works.
already_before=$(grep -Fc "already at verified commit" "$state_dir/pr-review-update/cron.log")
run_update
[[ "$(grep -Fc "already at verified commit" "$state_dir/pr-review-update/cron.log")" == $((already_before + 1)) ]] ||
    fail "updater failed with a lock path that contains a space"
update_locks="$lock_file"

# A review that holds the lock for a short time must delay the update, not skip it.
(
    exec 9>"$lock_file"
    flock -n 9 || exit 1
    sleep 2
) &
holder_pid=$!
sleep 0.5
already_count=$(grep -Fc "already at verified commit" "$state_dir/pr-review-update/cron.log")
run_update
wait "$holder_pid" || fail "test lock holder could not acquire the shared lock"
[[ "$(grep -Fc "already at verified commit" "$state_dir/pr-review-update/cron.log")" == $((already_count + 1)) ]] || \
    fail "updater skipped instead of waiting for the shared lock"

printf 'dirty\n' >"$source_dir/local-change"
if run_update; then
    fail "dirty source checkout was accepted"
fi
rm -- "$source_dir/local-change"

git -C "$source_dir" remote set-url origin "$test_dir/wrong.git"
if run_update; then
    fail "wrong origin remote was accepted"
fi
git -C "$source_dir" remote set-url origin "$upstream_repo"

printf 'next\n' >"$upstream_work/release.txt"
git -C "$upstream_work" add release.txt
git -C "$upstream_work" commit -m next >/dev/null
next_commit=$(git -C "$upstream_work" rev-parse HEAD)
git -C "$upstream_work" push publish main >/dev/null

touch "$verify_fail"
if run_update; then
    fail "failed verification was accepted"
fi
rm -- "$verify_fail"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$initial_commit" ]] || \
    fail "failed verification moved the live source checkout"
[[ "$(grep -Fc 'install:--role codex' "$trace_file")" == 1 ]] || \
    fail "installation ran after failed verification"
[[ "$(cat "$state_dir/pr-review-update/deployed")" == "$initial_commit" ]] || \
    fail "failed verification changed deployed state"

touch "$precheck_fail"
if run_update; then
    fail "failed crontab pre-check was accepted"
fi
rm -- "$precheck_fail"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$initial_commit" ]] || \
    fail "failed crontab pre-check moved the live source checkout"
[[ "$(grep -Fc 'install:--role codex' "$trace_file")" == 1 ]] || \
    fail "installation ran after failed crontab pre-check"
[[ "$(cat "$state_dir/pr-review-update/deployed")" == "$initial_commit" ]] || \
    fail "failed crontab pre-check changed deployed state"

touch "$install_fail"
if run_update; then
    fail "failed role installation was accepted"
fi
rm -- "$install_fail"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$initial_commit" ]] || \
    fail "failed role installation did not roll back the live source checkout"
[[ "$(cat "$state_dir/pr-review-update/deployed")" == "$initial_commit" ]] || \
    fail "failed role installation changed deployed state"

run_update
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$next_commit" ]] || \
    fail "source checkout did not fast-forward"
[[ "$(cat "$state_dir/pr-review-update/deployed")" == "$next_commit" ]] || \
    fail "fast-forwarded commit was not recorded"
[[ "$(grep -Fc 'install:--role codex' "$trace_file")" == 2 ]] || \
    fail "verified fast-forward did not run role install"

# shepherd role defaults source_dir to ~/.local/share/pr-shepherd/repo, lock to preflight.lock,
# and scrubs PR_SHEPHERD_* during candidate verification.
shepherd_home="$test_dir/shepherd-home"
shepherd_state="$test_dir/shepherd-state"
shepherd_cache="$test_dir/shepherd-cache"
shepherd_trace="$test_dir/shepherd-trace"
mkdir -p "$shepherd_home" "$shepherd_state" "$shepherd_cache"

PR_REVIEW_ROLE=shepherd \
PR_SHEPHERD_TEST_LEAK="should-be-scrubbed" \
PR_REVIEW_UPDATE_LOCK_WAIT=0 \
HOME="$shepherd_home" \
XDG_STATE_HOME="$shepherd_state" \
XDG_CACHE_HOME="$shepherd_cache" \
PR_REVIEW_UPDATE_UPSTREAM="$upstream_repo" \
PR_REVIEW_UPDATE_BRANCH=main \
UPDATE_TRACE="$shepherd_trace" \
UPDATE_VERIFY_FAIL="$verify_fail" \
UPDATE_PRECHECK_FAIL="$precheck_fail" \
UPDATE_INSTALL_FAIL="$install_fail" \
    "$project_dir/bin/pr-review-update"

[[ -d "$shepherd_home/.local/share/pr-shepherd/repo/.git" ]] || \
    fail "shepherd updater did not default source_dir to ~/.local/share/pr-shepherd/repo"
[[ "$(git -C "$shepherd_home/.local/share/pr-shepherd/repo" rev-parse HEAD)" == "$next_commit" ]] || \
    fail "shepherd updater did not clone expected commit"
[[ -f "$shepherd_cache/pr-shepherd/preflight.lock" ]] || \
    fail "shepherd updater did not default lock_files to preflight.lock"
[[ "$(grep -Fc 'precheck:--role shepherd --print-crontab' "$shepherd_trace")" == 1 ]] || \
    fail "shepherd crontab pre-check did not run"
[[ "$(grep -Fc 'install:--role shepherd' "$shepherd_trace")" == 1 ]] || \
    fail "shepherd role installer did not run"

# Holding the default preflight.lock must skip shepherd update when lock_wait=0.
exec 7>"$shepherd_cache/pr-shepherd/preflight.lock"
flock -n 7 || fail "could not acquire shepherd preflight.lock"
PR_REVIEW_ROLE=shepherd \
PR_REVIEW_UPDATE_LOCK_WAIT=0 \
HOME="$shepherd_home" \
XDG_STATE_HOME="$shepherd_state" \
XDG_CACHE_HOME="$shepherd_cache" \
PR_REVIEW_UPDATE_UPSTREAM="$upstream_repo" \
PR_REVIEW_UPDATE_BRANCH=main \
UPDATE_TRACE="$shepherd_trace" \
UPDATE_VERIFY_FAIL="$verify_fail" \
UPDATE_PRECHECK_FAIL="$precheck_fail" \
UPDATE_INSTALL_FAIL="$install_fail" \
    "$project_dir/bin/pr-review-update"
flock -u 7
exec 7>&-
grep -Fq "shared lock $shepherd_cache/pr-shepherd/preflight.lock is busy after 0s; update skipped" \
    "$shepherd_state/pr-review-update/cron.log" || fail "shepherd updater ignored busy preflight.lock"

empty_tree=$(git -C "$upstream_work" mktree </dev/null)
rewritten_commit=$(printf 'rewritten history\n' | git -C "$upstream_work" commit-tree "$empty_tree")
git -C "$upstream_work" push --force publish \
    "$rewritten_commit:refs/heads/main" >/dev/null
if run_update; then
    fail "non-fast-forward canonical history was accepted"
fi
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$next_commit" ]] || \
    fail "non-fast-forward attempt changed the source checkout"
[[ "$(grep -Fc 'install:--role codex' "$trace_file")" == 2 ]] || \
    fail "non-fast-forward attempt ran installation"

grep -Fq "shared lock $lock_file is busy after 0s; update skipped" \
    "$state_dir/pr-review-update/cron.log" || fail "busy update was not logged"
grep -Fq 'source checkout has local changes' \
    "$state_dir/pr-review-update/cron.log" || fail "dirty checkout refusal was not logged"
grep -Fq 'is not a fast-forward' \
    "$state_dir/pr-review-update/cron.log" || fail "history rewrite refusal was not logged"

printf 'pr-review-update tests passed\n'
