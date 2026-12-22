#!/usr/bin/env bash
# Crontab text keeps $HOME literal so the cron shell expands it at run time.
# shellcheck disable=SC2016
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

# Isolate HOME and override env so a host's live ~/.config/pr-review/host.env cannot leak into fixture runs.
export HOME="$test_dir/isolated-home"
mkdir -p "$HOME"
unset PR_REVIEW_HOST_OVERRIDE_FILE

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        fail "$message"
    fi
}

# Run install.sh from a fixture clone with a fixed https origin.
# The result then does not depend on how the developer cloned this repository.
install_dir="$test_dir/install-fixture"
git init -q "$install_dir"
cp -R "$project_dir/install.sh" "$project_dir/hosts" "$install_dir/"
git -C "$install_dir" remote add origin https://github.com/thelarklan/pr-review.git

codex_cron=$("$install_dir/install.sh" --role codex --print-crontab)
assert_contains "$codex_cron" '* * * * * /usr/bin/flock -n "$HOME/.cache/pr-review/cron.lock"' "codex must run each minute"
assert_contains "$codex_cron" 'PR_REVIEW_CODEX_MODEL=gpt-6.2-sol' "codex model mismatch"
assert_contains "$codex_cron" 'PR_REVIEW_CODEX_EFFORT=medium' "codex effort mismatch"
assert_contains "$codex_cron" 'PR_REVIEW_CODEX_DELTA_MODEL=gpt-6.1-terra' "codex delta model mismatch"
assert_contains "$codex_cron" 'PR_REVIEW_CODEX_DELTA_EFFORT=medium' "codex delta effort mismatch"
assert_contains "$codex_cron" 'PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT=low' "codex clean-merge effort mismatch"
assert_contains "$codex_cron" "$install_dir/bin/pr-review-cron" "codex runner path mismatch"
assert_contains "$codex_cron" '19 * * * * ' "codex updater schedule missing"
assert_contains "$codex_cron" "$install_dir/bin/pr-review-update" "codex updater path mismatch"
assert_contains "$codex_cron" 'PR_REVIEW_OWNER=thelarklan,thelarklanlabs' "codex owner list missing"

printf '\nPR_REVIEW_WRAPPER_SUBMIT=1\n' >>"$install_dir/hosts/codex.env"
wrapper_cron=$("$install_dir/install.sh" --role codex --print-crontab)
assert_contains "$wrapper_cron" 'PR_REVIEW_WRAPPER_SUBMIT=1' "wrapper mode missing from cron"
printf '\nPR_REVIEW_SANDBOX_USER=pr-review-sandbox\nPR_REVIEW_PROXY_ENABLED=1\nPR_REVIEW_PROXY_USER=pr-review-proxy\n' >>"$install_dir/hosts/codex.env"
sandbox_cron=$("$install_dir/install.sh" --role codex --print-crontab)
assert_contains "$sandbox_cron" 'PR_REVIEW_SANDBOX_USER=pr-review-sandbox' "sandbox user missing from cron"
assert_contains "$sandbox_cron" 'PR_REVIEW_PROXY_ENABLED=1' "proxy enabled missing from cron"
assert_contains "$sandbox_cron" 'PR_REVIEW_PROXY_USER=pr-review-proxy' "proxy user missing from cron"

for bad_line in \
    'PR_REVIEW_SANDBOX_USER=Bad;User' \
    'PR_REVIEW_PROXY_ENABLED=2' \
    'PR_REVIEW_PROXY_USER=BadUser'; do
    cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env"
    printf '\nPR_REVIEW_WRAPPER_SUBMIT=1\n%s\n' "$bad_line" >>"$install_dir/hosts/codex.env"
    if "$install_dir/install.sh" --role codex --print-crontab >"$test_dir/invalid-sb.out" 2>"$test_dir/invalid-sb.err"; then
        fail "installer accepted invalid sandbox/proxy setting: $bad_line"
    fi
    [[ ! -s "$test_dir/invalid-sb.out" ]] || fail "installer rendered output for invalid setting: $bad_line"
done

# PR_REVIEW_SANDBOX_USER without PR_REVIEW_WRAPPER_SUBMIT=1 must be rejected.
cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env"
printf '\nPR_REVIEW_SANDBOX_USER=pr-review-sandbox\n' >>"$install_dir/hosts/codex.env"
if "$install_dir/install.sh" --role codex --print-crontab >/dev/null 2>"$test_dir/sb-nowrap.err"; then
    fail "installer accepted PR_REVIEW_SANDBOX_USER without PR_REVIEW_WRAPPER_SUBMIT=1"
fi
grep -Fq PR_REVIEW_WRAPPER_SUBMIT "$test_dir/sb-nowrap.err" || fail "missing wrapper requirement diagnostic for sandbox user"

cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env"
printf '\nPR_REVIEW_WRAPPER_SUBMIT=2\n' >>"$install_dir/hosts/codex.env"
if "$install_dir/install.sh" --role codex --print-crontab >"$test_dir/invalid-wrapper.out" 2>"$test_dir/invalid-wrapper.err"; then
    fail "installer accepted invalid wrapper mode"
fi
grep -Fq PR_REVIEW_WRAPPER_SUBMIT "$test_dir/invalid-wrapper.err" || fail "missing wrapper mode diagnostic"
[[ ! -s "$test_dir/invalid-wrapper.out" ]] || fail "installer rendered invalid wrapper mode"
cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env"

claude_cron=$("$install_dir/install.sh" --role claude --print-crontab)
assert_contains "$claude_cron" '* * * * * /usr/bin/flock -n "$HOME/.cache/pr-review/cron.lock"' "claude must run each minute"
assert_contains "$claude_cron" 'PR_REVIEW_CLAUDE_MODEL=claude-opus-5-6' "claude model mismatch"
assert_contains "$claude_cron" 'PR_REVIEW_CLAUDE_EFFORT=medium' "claude effort mismatch"
assert_contains "$claude_cron" 'PR_REVIEW_PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"' "claude PATH missing"

assert_contains "$claude_cron" 'PR_REVIEW_CLAUDE_DELTA_MODEL=claude-opus-5-6' "claude delta model mismatch"
assert_contains "$claude_cron" 'PR_REVIEW_CLAUDE_DELTA_EFFORT=medium' "claude delta effort mismatch"

for invalid in 'two words' 'opus;false'; do
    printf '\nPR_REVIEW_CLAUDE_DELTA_MODEL=%q\n' "$invalid" >>"$install_dir/hosts/claude.env"
    if "$install_dir/install.sh" --role claude --print-crontab >"$test_dir/invalid.out" 2>"$test_dir/invalid.err"; then
        fail "installer accepted an unsafe delta model"
    fi
    grep -Fq PR_REVIEW_CLAUDE_DELTA_MODEL "$test_dir/invalid.err" || fail "missing delta model diagnostic"
    [[ ! -s "$test_dir/invalid.out" ]] || fail "installer rendered an unsafe crontab"
done

cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env.bak"
printf '\nPR_REVIEW_CODEX_CLEAN_MERGE_EFFORT=%q\n' 'low;false' >>"$install_dir/hosts/codex.env"
if "$install_dir/install.sh" --role codex --print-crontab >"$test_dir/invalid-cm.out" 2>"$test_dir/invalid-cm.err"; then
    fail "installer accepted an unsafe clean-merge effort"
fi
grep -Fq PR_REVIEW_CODEX_CLEAN_MERGE_EFFORT "$test_dir/invalid-cm.err" || fail "missing clean-merge effort diagnostic"
[[ ! -s "$test_dir/invalid-cm.out" ]] || fail "installer rendered an unsafe clean-merge crontab"
mv -f -- "$install_dir/hosts/codex.env.bak" "$install_dir/hosts/codex.env"

gemini_cron=$("$install_dir/install.sh" --role gemini --print-crontab)
assert_contains "$gemini_cron" '* * * * * /usr/bin/flock -n "$HOME/.cache/pr-review/cron.lock"' "gemini must run each minute"
assert_contains "$gemini_cron" 'PR_REVIEW_GEMINI_DRIVER=agy' "gemini driver mismatch"
assert_contains "$gemini_cron" 'PR_REVIEW_ANTIGRAVITY_MODEL=gemini-4-neon-medium' "gemini model mismatch"
assert_contains "$gemini_cron" 'PR_REVIEW_ANTIGRAVITY_EFFORT=""' "gemini effort should be empty"
assert_contains "$gemini_cron" 'PR_REVIEW_ANTIGRAVITY_DELTA_MODEL=gemini-helium-medium' "gemini delta model mismatch"
assert_contains "$gemini_cron" 'PR_REVIEW_ANTIGRAVITY_DELTA_EFFORT=""' "gemini delta effort should be empty"
assert_contains "$gemini_cron" 'PR_REVIEW_GEMINI_FALLBACK_MODEL="gemini-4-hydrogen"' "gemini fallback model mismatch"
cp -- "$project_dir/hosts/codex.env" "$install_dir/hosts/codex.env.bak"
grep -v '^PR_REVIEW_CODEX_DELTA_' "$install_dir/hosts/codex.env.bak" >"$install_dir/hosts/codex.env"
codex_no_delta_cron=$("$install_dir/install.sh" --role codex --print-crontab)
[[ "$codex_no_delta_cron" != *"_DELTA_"* ]] || fail "unset delta options appeared in codex crontab"
mv -f -- "$install_dir/hosts/codex.env.bak" "$install_dir/hosts/codex.env"
cp -- "$project_dir/hosts/gemini.env" "$install_dir/hosts/gemini.env.bak"
grep -v '^PR_REVIEW_ANTIGRAVITY_DELTA_' "$install_dir/hosts/gemini.env.bak" >"$install_dir/hosts/gemini.env"
gemini_no_delta_cron=$("$install_dir/install.sh" --role gemini --print-crontab)
[[ "$gemini_no_delta_cron" != *"_DELTA_"* ]] || fail "unset delta options appeared in gemini crontab"
mv -f -- "$install_dir/hosts/gemini.env.bak" "$install_dir/hosts/gemini.env"
for cron in "$codex_cron" "$claude_cron" "$gemini_cron"; do
    assert_contains "$cron" 'PR_REVIEW_LABEL=bot-review' "bot cron line is missing the opt-in label"
    assert_contains "$cron" 'PR_REVIEW_COHORT=larkbot-codex,larkbot-claude,larkbot-gemini' "bot cron line is missing the review cohort"
done

# services schedules only the quorum configs that exist.
services_home="$test_dir/services-home"
mkdir -p "$services_home/.config/pr-review"
touch "$services_home/.config/pr-review/thelarklanlabs.env"
org_only_cron=$(HOME="$services_home" "$install_dir/install.sh" --role services --print-crontab 2>"$test_dir/org-only.err")
[[ "$(grep -c 'bin/pr-review-quorum"' <<<"$org_only_cron")" == 1 ]] ||
    fail "organization-only rebuild must schedule one quorum job"
assert_contains "$org_only_cron" 'PR_REVIEW_UPDATE_LOCK="$HOME/.cache/pr-review-quorum/thelarklanlabs.lock"' \
    "organization-only updater lock mismatch"
grep -Fq 'not scheduling $HOME/.config/pr-review/pr-review-quorum.env' "$test_dir/org-only.err" ||
    fail "skipped config was not reported"
empty_home="$test_dir/empty-home"
mkdir -p "$empty_home"
if HOME="$empty_home" "$install_dir/install.sh" --role services --print-crontab >/dev/null 2>&1; then
    fail "services schedule without any quorum config was accepted"
fi

touch "$services_home/.config/pr-review/pr-review-quorum.env"
services_cron=$(HOME="$services_home" "$install_dir/install.sh" --role services --print-crontab)
assert_contains "$services_cron" '* * * * * ' "services schedule missing"
assert_contains "$services_cron" '/pr-review-quorum.lock" /usr/bin/env QUORUM_CONFIG_FILE="$HOME/.config/pr-review/pr-review-quorum.env"' "services user-account config missing"
assert_contains "$services_cron" '/thelarklanlabs.lock" /usr/bin/env QUORUM_CONFIG_FILE="$HOME/.config/pr-review/thelarklanlabs.env"' "services organization config missing"
assert_contains "$services_cron" '>>"$HOME/.local/state/pr-review-quorum/pr-review-quorum.log" 2>&1' "user-account quorum log missing"
assert_contains "$services_cron" '>>"$HOME/.local/state/pr-review-quorum/thelarklanlabs.log" 2>&1' "organization quorum log missing"
assert_contains "$services_cron" 'QUORUM_STATUS_FILE="$HOME/.local/state/pr-review-quorum/pr-review-quorum.status"' \
    "user-account quorum status file missing"
assert_contains "$services_cron" 'QUORUM_STATUS_FILE="$HOME/.local/state/pr-review-quorum/thelarklanlabs.status"' \
    "organization quorum status file missing"
[[ "$(grep -c 'bin/pr-review-quorum"' <<<"$services_cron")" == 2 ]] || \
    fail "services must run one quorum pass per config"
assert_contains "$services_cron" "$install_dir/bin/pr-review-quorum" "services quorum path mismatch"
assert_contains "$services_cron" 'PR_REVIEW_UPDATE_LOCK="$HOME/.cache/pr-review-quorum/pr-review-quorum.lock:$HOME/.cache/pr-review-quorum/thelarklanlabs.lock"' "services updater must hold both evaluator locks"

# The updater URL comes from the origin remote of the clone.
remote_clone="$test_dir/remote-clone"
git init -q "$remote_clone"
cp -R "$project_dir/install.sh" "$project_dir/hosts" "$remote_clone/"
git -C "$remote_clone" remote add origin https://github.com/example-org/pr-review.git
remote_cron=$("$remote_clone/install.sh" --role codex --print-crontab)
assert_contains "$remote_cron" 'PR_REVIEW_UPDATE_UPSTREAM=https://github.com/example-org/pr-review.git ' \
    "updater URL did not follow the origin remote"
git -C "$remote_clone" remote set-url origin 'https://github.com/x/y.git;touch /tmp/pwned'
if "$remote_clone/install.sh" --role codex --print-crontab >/dev/null 2>&1; then
    fail "unsafe origin URL was written into the crontab"
fi

# Hosts pull without credentials, so an SSH origin is refused with a clear message.
# A developer clone with an SSH origin still passes verify.sh, because the checks above use the fixture.
git -C "$remote_clone" remote set-url origin git@github.com:thelarklan/pr-review.git
if "$remote_clone/install.sh" --role codex --print-crontab >/dev/null 2>"$test_dir/ssh.err"; then
    fail "SSH origin was written into the crontab"
fi
grep -Fq 'origin remote must be an https URL' "$test_dir/ssh.err" ||
    fail "SSH origin refusal was not explained"

for out in "$codex_cron" "$claude_cron" "$gemini_cron" "$services_cron"; do
    if [[ "$out" == *".local/bin/pr-review-"* ]]; then
        fail "rendered crontab still references ~/.local/bin/pr-review-*"
    fi
done

fake_home="$test_dir/home"
mkdir -p "$fake_home"
HOME="$fake_home" "$install_dir/install.sh" --role services --no-crontab >/dev/null
[[ -d "$fake_home/.cache/pr-review-quorum" ]] || fail "services cache directory missing"
[[ -d "$fake_home/.local/state/pr-review-quorum" ]] || fail "services state directory missing"
[[ -d "$fake_home/.local/state/pr-review-update" ]] || fail "updater state directory missing"
HOME="$fake_home" "$install_dir/install.sh" --role codex --no-crontab >/dev/null
[[ -d "$fake_home/.local/share/pr-review/work/repos" ]] || fail "bot bare-repo cache directory missing"
[[ -d "$fake_home/.local/share/pr-review/work/prs" ]] || fail "bot per-PR worktree directory missing"

fake_bin="$test_dir/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/crontab" <<EOF
#!/usr/bin/env bash
set -euo pipefail
store="$test_dir/crontab.store"
if [[ "\${1:-}" == "-l" ]]; then
    if [[ -f "\$store" ]]; then
        cat "\$store"
        exit 0
    fi
    exit 1
fi
# Real crontab accepts a file argument or "-" for standard input.
source_file="\${1:--}"
cat -- "\$source_file" >"\$store.next"
mv -f -- "\$store.next" "\$store"
EOF
chmod +x "$fake_bin/crontab"

printf '0 3 * * * /usr/local/bin/unrelated-job\n' >"$test_dir/crontab.store"
PATH="$fake_bin:$PATH" HOME="$fake_home" "$install_dir/install.sh" --role codex >/dev/null
PATH="$fake_bin:$PATH" HOME="$fake_home" "$install_dir/install.sh" --role codex >/dev/null
installed_store=$(<"$test_dir/crontab.store")
assert_contains "$installed_store" '/usr/local/bin/unrelated-job' "unrelated cron job was lost"
[[ "$(grep -Fc '# BEGIN pr-review' <<<"$installed_store")" == 1 ]] || \
    fail "install.sh duplicated managed crontab block"

# A services install records when it first schedules each quorum poll, for bin/pr-review-health.
PATH="$fake_bin:$PATH" HOME="$services_home" "$install_dir/install.sh" --role services >/dev/null
for config_name in pr-review-quorum thelarklanlabs; do
    [[ -f "$services_home/.local/state/pr-review-quorum/$config_name.scheduled" ]] ||
        fail "services install did not record the schedule time of $config_name"
done
touch -d '2 hours ago' "$services_home/.local/state/pr-review-quorum/thelarklanlabs.scheduled"
PATH="$fake_bin:$PATH" HOME="$services_home" "$install_dir/install.sh" --role services >/dev/null
[[ -n "$(find "$services_home/.local/state/pr-review-quorum/thelarklanlabs.scheduled" -mmin +60)" ]] ||
    fail "a second services install must keep the first schedule time"
# Preserved crontab lines must not create schedule files or stop the install.
rm -f "$services_home/.local/state/pr-review-quorum/"*.scheduled
printf '# QUORUM_STATUS_FILE="$HOME/absent-dir/backup.status"\n' >"$test_dir/crontab.store"
PATH="$fake_bin:$PATH" HOME="$services_home" "$install_dir/install.sh" --role services >/dev/null ||
    fail "a preserved crontab comment stopped the services install"
[[ -f "$services_home/.local/state/pr-review-quorum/thelarklanlabs.scheduled" ]] ||
    fail "the managed schedule file was not written"
[[ ! -e "$services_home/absent-dir" ]] || fail "a preserved crontab line created a schedule file"
# Write the schedule files from the block that was installed, even when a config moves after the install.
moving_bin="$test_dir/moving-bin"
mkdir -p "$moving_bin"
cat >"$moving_bin/crontab" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-l" ]]; then
    exit 1
fi
cat -- "\$1" >"$test_dir/crontab.moving"
mv "\$HOME/.config/pr-review/thelarklanlabs.env" "$test_dir/thelarklanlabs.env.moved"
EOF
chmod +x "$moving_bin/crontab"
rm -f "$services_home/.local/state/pr-review-quorum/"*.scheduled
PATH="$moving_bin:$PATH" HOME="$services_home" "$install_dir/install.sh" --role services >/dev/null ||
    fail "the services install with a moving config failed"
mv "$test_dir/thelarklanlabs.env.moved" "$services_home/.config/pr-review/thelarklanlabs.env"
grep -Fq 'QUORUM_CONFIG_FILE="$HOME/.config/pr-review/thelarklanlabs.env"' "$test_dir/crontab.moving" ||
    fail "the installed crontab is missing the organization job"
[[ -f "$services_home/.local/state/pr-review-quorum/thelarklanlabs.scheduled" ]] ||
    fail "an installed job has no schedule file"

# Reject root/overlapping sandbox identities and gemini+agy+proxy; accept gemini driver + proxy + egress.
sandbox_bad_dir="$test_dir/sandbox-bad-install"
cp -R -- "$install_dir" "$sandbox_bad_dir"
for bad_lines in \
    $'PR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_SANDBOX_USER=root' \
    $'PR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_SANDBOX_USER=pr-review-sandbox\nPR_REVIEW_PROXY_USER=root' \
    $'PR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_SANDBOX_USER=sameuser\nPR_REVIEW_PROXY_USER=sameuser' \
    $'PR_REVIEW_EGRESS_REQUIRED=2'; do
    cp -- "$install_dir/hosts/codex.env" "$sandbox_bad_dir/hosts/codex.env"
    printf '\n%s\n' "$bad_lines" >>"$sandbox_bad_dir/hosts/codex.env"
    status=0
    "$sandbox_bad_dir/install.sh" --role codex --print-crontab >/dev/null 2>&1 || status=$?
    [[ "$status" == 2 ]] || fail "install.sh accepted invalid sandbox config ($bad_lines) with exit $status"
done

cp -- "$install_dir/hosts/gemini.env" "$sandbox_bad_dir/hosts/gemini.env"
printf '\nPR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_PROXY_ENABLED=1\n' >>"$sandbox_bad_dir/hosts/gemini.env"
status=0
"$sandbox_bad_dir/install.sh" --role gemini --print-crontab >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]] || fail "install.sh must reject gemini+agy with PR_REVIEW_PROXY_ENABLED=1 (exit $status)"

cp -- "$install_dir/hosts/gemini.env" "$sandbox_bad_dir/hosts/gemini.env"
sed -i 's/^PR_REVIEW_GEMINI_DRIVER=.*/PR_REVIEW_GEMINI_DRIVER=gemini/' "$sandbox_bad_dir/hosts/gemini.env"
printf '\nPR_REVIEW_WRAPPER_SUBMIT=1\nPR_REVIEW_SANDBOX_USER=pr-review-sandbox\nPR_REVIEW_PROXY_ENABLED=1\nPR_REVIEW_PROXY_USER=pr-review-proxy\nPR_REVIEW_EGRESS_REQUIRED=1\nPR_REVIEW_GEMINI_MODEL=gemini-4-neon\nPR_REVIEW_GEMINI_DELTA_MODEL=gemini-helium\n' >>"$sandbox_bad_dir/hosts/gemini.env"
gem_proxy_cron=$("$sandbox_bad_dir/install.sh" --role gemini --print-crontab)
assert_contains "$gem_proxy_cron" 'PR_REVIEW_GEMINI_DRIVER=gemini' "gemini proxy crontab missing driver=gemini"
assert_contains "$gem_proxy_cron" 'PR_REVIEW_GEMINI_MODEL=gemini-4-neon' "gemini proxy crontab missing PR_REVIEW_GEMINI_MODEL"
assert_contains "$gem_proxy_cron" 'PR_REVIEW_GEMINI_DELTA_MODEL=gemini-helium' "gemini proxy crontab missing PR_REVIEW_GEMINI_DELTA_MODEL"
assert_contains "$gem_proxy_cron" 'PR_REVIEW_EGRESS_REQUIRED=1' "gemini proxy crontab missing PR_REVIEW_EGRESS_REQUIRED=1"

# Untracked ~/.config/pr-review/host.env overrides work without modifying tracked hosts/*.env.
override_home="$test_dir/override-home"
mkdir -p "$override_home/.config/pr-review"
cat >"$override_home/.config/pr-review/host.env" <<'EOF'
PR_REVIEW_WRAPPER_SUBMIT=1
PR_REVIEW_SANDBOX_USER=pr-review-sandbox
PR_REVIEW_PROXY_ENABLED=1
PR_REVIEW_PROXY_USER=pr-review-proxy
EOF
chmod 0600 "$override_home/.config/pr-review/host.env"
override_cron=$(HOME="$override_home" "$install_dir/install.sh" --role codex --print-crontab)
assert_contains "$override_cron" 'PR_REVIEW_WRAPPER_SUBMIT=1' "host.env override missing wrapper submit"
assert_contains "$override_cron" 'PR_REVIEW_SANDBOX_USER=pr-review-sandbox' "host.env override missing sandbox user"
assert_contains "$override_cron" 'PR_REVIEW_PROXY_ENABLED=1' "host.env override missing proxy enabled"
assert_contains "$override_cron" 'PR_REVIEW_PROXY_USER=pr-review-proxy' "host.env override missing proxy user"

chmod 0666 "$override_home/.config/pr-review/host.env"
if HOME="$override_home" "$install_dir/install.sh" --role codex --print-crontab >/dev/null 2>&1; then
    fail "install.sh accepted world-writable host.env override"
fi

# shepherd role renders 5-minute preflight + hourly updater sharing preflight.lock and creates shepherd dirs.
shepherd_cron=$("$install_dir/install.sh" --role shepherd --print-crontab)
assert_contains "$shepherd_cron" '*/5 * * * * /usr/bin/flock -n "$HOME/.cache/pr-shepherd/preflight.lock" /usr/bin/env PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" PR_REVIEW_ROLE=shepherd PR_SHEPHERD_CONFIG_FILE="$HOME/.config/pr-shepherd/shepherd.env" "'"$install_dir"'/bin/pr-shepherd-preflight" >>"$HOME/.local/state/pr-shepherd/preflight.log" 2>&1' "shepherd preflight cron line mismatch"
assert_contains "$shepherd_cron" '19 * * * * /usr/bin/env PR_REVIEW_ROLE=shepherd PR_REVIEW_UPDATE_SOURCE="'"$install_dir"'" PR_REVIEW_UPDATE_UPSTREAM=https://github.com/thelarklan/pr-review.git PR_REVIEW_UPDATE_LOCK="$HOME/.cache/pr-shepherd/preflight.lock" "'"$install_dir"'/bin/pr-review-update"' "shepherd updater cron line mismatch"
if [[ "$shepherd_cron" == *"CHANGE_ME"* ]]; then
    fail "shepherd crontab contains placeholder"
fi

# Shepherd updater lock always matches preflight flock even if an explicit host override sets PR_REVIEW_UPDATE_LOCK.
shepherd_override="$test_dir/shepherd-override.env"
printf 'PR_REVIEW_UPDATE_LOCK=/tmp/other-shepherd.lock\n' >"$shepherd_override"
chmod 0600 "$shepherd_override"
shepherd_override_cron=$(PR_REVIEW_HOST_OVERRIDE_FILE="$shepherd_override" "$install_dir/install.sh" --role shepherd --print-crontab)
assert_contains "$shepherd_override_cron" 'PR_REVIEW_UPDATE_LOCK="$HOME/.cache/pr-shepherd/preflight.lock"' "shepherd override must not decouple updater lock from preflight flock"

shepherd_home="$test_dir/shepherd-home"
mkdir -p "$shepherd_home"
HOME="$shepherd_home" "$install_dir/install.sh" --role shepherd --no-crontab >/dev/null
for req_dir in \
    "$shepherd_home/.cache/pr-shepherd" \
    "$shepherd_home/.local/share/pr-shepherd/repos" \
    "$shepherd_home/.local/state/pr-shepherd/prs" \
    "$shepherd_home/.local/state/pr-shepherd/preflight" \
    "$shepherd_home/.local/state/pr-shepherd/locks" \
    "$shepherd_home/projects/efforts/pr-shepherd" \
    "$shepherd_home/.local/state/pr-review-update"; do
    [[ -d "$req_dir" ]] || fail "shepherd install missing directory: $req_dir"
done

if "$install_dir/install.sh" --role unknown >/dev/null 2>&1; then
    fail "invalid role succeeded"
fi

printf 'install tests passed\n'
