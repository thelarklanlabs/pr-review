#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
metrics="$project_dir/scripts/review-metrics.py"

python3 - "$test_dir" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])

def review(repo, pr, mode, verdict, findings, duration, fallback=False):
    return {
        "ts": "2026-12-19T12:00:00-07:00", "repo": repo, "pr": pr, "head": "a" * 40,
        "mode": mode, "round": 1, "provider": "claude", "model": "opus", "effort": "medium",
        "verdict": verdict, "duration_s": duration, "fallback": fallback,
        "findings": [
            {"severity": severity, "category": category, "file": path, "line": 42}
            for severity, category, path in findings
        ],
    }

reviews = [
    review("owner/private-source", 12345, "first-pass", "CHANGES_REQUESTED", [
        ("advisory", "tests", "boundary.py"), ("blocking", "correctness", "far.py"),
        ("advisory", "security", "auth.py"), ("advisory", "data_loss", "storage.py"),
        ("blocking", "correctness", "too-late.py"),
    ], 10),
    review("owner/public-source", 7, "delta-re-review", "APPROVED",
           [("blocking", "correctness", "app.py")], 20, True),
    review("owner/public-source", 8, "same-head-followup", "APPROVED",
           [("blocking", "correctness", "app.py")], 30),
    review("owner/extra-private", 54321, "rebased-re-review", "COMMENTED", [], 40),
]
(root / "reviews.jsonl").write_text("".join(json.dumps(row) + "\n" for row in reviews))

def commit(sha, *files, committed_at="2026-12-19T20:00:00Z"):
    return {
        "sha": sha * 40, "committed_at": committed_at,
        "files": [{"filename": path, "patch": f"@@ -{line},1 +{line},1 @@\n-old\n+new"}
                  for path, line in files],
    }

private_pr = {
    "repo": "owner/private-source", "pr": 12345, "state": "MERGED", "private": True,
    "approved_at": "2026-12-19T20:30:00Z",
    "commits": [
        commit("a", ("far.py", 42)),
        commit("b", ("boundary.py", 47), ("far.py", 60)),
        commit("c", ("too-late.py", 42), committed_at="2026-12-19T21:00:00Z"),
    ],
}
public_waiver = {
    "repo": "owner/public-source", "pr": 7, "state": "MERGED",
    "commits": [commit("a"), commit("b", ("app.py", 42))],
    "waivers": [{"bot": "larkbot-claude", "head": "a" * 40}],
}
abandoned = {**public_waiver, "pr": 8, "state": "CLOSED"}
unreviewed = {"repo": "owner/public-source", "pr": 9, "state": "MERGED"}
(root / "prs.json").write_text(json.dumps({"prs": [private_pr, public_waiver, abandoned, unreviewed]}))
PY

python3 "$metrics" --input "$test_dir/reviews.jsonl" --pr-data "$test_dir/prs.json" \
    --output-dir "$test_dir/report" --redact-private --private-repo owner/extra-private
[[ "$(stat -c %a "$test_dir/report")" == 700 ]]
[[ "$(stat -c %a "$test_dir/report/metrics.json")" == 600 ]]
[[ "$(stat -c %a "$test_dir/report/metrics.md")" == 600 ]]
if grep -Eq 'owner/(private-source|extra-private)|12345|54321' "$test_dir/report/metrics.json" "$test_dir/report/metrics.md"; then
    printf 'FAIL: private repository or PR number leaked\n' >&2
    exit 1
fi

python3 - "$test_dir/report/metrics.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    report = json.load(source)
assert report["cohort"] == {"merged_prs": 3, "abandoned_prs": 1, "total_closed_prs": 4}
assert report["providers"]["claude"] == {
    "total_reviews": 4, "first_pass": 2, "delta": 2, "changes_requested_rate": 0.25,
    "approval_rate": 0.5, "fallback_count": 1, "median_duration_s": 25,
    "finding_outcomes": {"fixed": 1, "waived": 1, "abandoned": 1, "unresolved": 4},
    "buried_advisory": 3,
}
by_pr = {(row["repo"], row["pr"]): row for row in report["reviews"]}
private = by_pr[("private-repo-2", "#<redacted>")]
assert ("private-repo-1", "#<redacted>") in by_pr
assert {f["file"]: f["outcome"] for f in private["findings"]} == {
    "boundary.py": "fixed", "far.py": "unresolved", "auth.py": "unresolved",
    "storage.py": "unresolved", "too-late.py": "unresolved",
}
assert by_pr[("owner/public-source", 7)]["findings"][0]["outcome"] == "waived"
assert by_pr[("owner/public-source", 8)]["findings"][0]["outcome"] == "abandoned"
PY

git init -q "$test_dir/repo"
if python3 "$metrics" --input "$test_dir/reviews.jsonl" --output-dir "$test_dir/repo/nested/report" \
    >"$test_dir/repo.out" 2>"$test_dir/repo.err"; then
    printf 'FAIL: wrote private metrics inside a Git worktree\n' >&2
    exit 1
fi
grep -Fq 'Git working tree' "$test_dir/repo.err"
[[ ! -e "$test_dir/repo/nested" ]]
python3 "$metrics" --input "$test_dir/reviews.jsonl" --output-dir "$test_dir/repo/report" \
    --allow-repo-output --format json
[[ ! -e "$test_dir/repo/report/metrics.md" ]]

cat >"$test_dir/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
expected_cmd='if [ -f ~/.local/state/pr-review/reviews.jsonl ]; then cat -- ~/.local/state/pr-review/reviews.jsonl; fi'
[[ "$1" == -o && "$2" == BatchMode=yes && "$3" == -o && "$4" == ConnectTimeout=10 && "$5" == -- && "$7" == "$expected_cmd" ]]
case "$6" in
    fixture-host)
        cat "$(dirname "$0")/reviews.jsonl"
        ;;
    empty-host)
        exit 0
        ;;
    down-host)
        exit 255
        ;;
    *)
        exit 1
        ;;
esac
SH
chmod 0755 "$test_dir/ssh"
PR_REVIEW_SSH_BIN="$test_dir/ssh" python3 "$metrics" --ssh-host down-host --ssh-host empty-host --ssh-host fixture-host \
    --output-dir "$test_dir/ssh-report" --format markdown 2>"$test_dir/ssh.err"
[[ ! -e "$test_dir/ssh-report/metrics.json" ]]
grep -Fq 'owner/public-source' "$test_dir/ssh-report/metrics.md"
grep -Fq 'skipping host down-host' "$test_dir/ssh.err"
if PR_REVIEW_SSH_BIN="$test_dir/ssh" python3 "$metrics" --strict --ssh-host down-host --ssh-host fixture-host \
    --output-dir "$test_dir/ssh-strict" --format json >/dev/null 2>&1; then
    printf 'FAIL: --strict must fail when an SSH host fails\n' >&2
    exit 1
fi
if PR_REVIEW_SSH_BIN="$test_dir/ssh" python3 "$metrics" --ssh-host down-host \
    --output-dir "$test_dir/ssh-all-down" --format json >/dev/null 2>&1; then
    printf 'FAIL: must fail when every SSH host fails\n' >&2
    exit 1
fi

# Corrupt JSONL lines warn and skip by default, fail under --strict; existing dir keeps its mode while report files stay 600.
cp "$test_dir/reviews.jsonl" "$test_dir/corrupt.jsonl"
printf '{bad json\n' >>"$test_dir/corrupt.jsonl"
mkdir -p "$test_dir/loose-dir"
chmod 0755 "$test_dir/loose-dir"
python3 "$metrics" --input "$test_dir/corrupt.jsonl" --output-dir "$test_dir/loose-dir" --format json 2>"$test_dir/corrupt.err"
grep -Fq 'skipping corrupt JSON line' "$test_dir/corrupt.err"
[[ "$(stat -c %a "$test_dir/loose-dir")" == 755 ]]
[[ "$(stat -c %a "$test_dir/loose-dir/metrics.json")" == 600 ]]
if python3 "$metrics" --strict --input "$test_dir/corrupt.jsonl" --output-dir "$test_dir/loose-dir" --format json >/dev/null 2>&1; then
    printf 'FAIL: --strict must reject corrupt JSONL lines\n' >&2
    exit 1
fi

# Telemetry parser ignores host:port/time tokens, does not tag "author" as security, and handles bold Non-blocking notes.
telemetry="$project_dir/scripts/review-telemetry.py"
python3 "$telemetry" "$test_dir/tel.jsonl" owner/repo 7 "$(printf '%040d' 0 | tr 0 a)" first-pass 1 claude opus medium CHANGES_REQUESTED 12 false <<'JSON'
{"body":"Server at localhost:8080 and 127.0.0.1:8080 at 10:30 fails for author in bin/app:42.\n\n**Non-blocking notes**\n- Consider docs/guide.md:9."}
[]
JSON
jq -e '(.findings | length == 2) and
    (.findings[0] == {"severity":"blocking","category":"correctness","file":"bin/app","line":42}) and
    (.findings[1] == {"severity":"advisory","category":"consistency","file":"docs/guide.md","line":9})' \
    "$test_dir/tel.jsonl" >/dev/null

# Older gh versions concatenate JSON pages without --slurp.
jq -c 'select(.pr == 12345 or .pr == 54321)' "$test_dir/reviews.jsonl" >"$test_dir/github-input.jsonl"
cat >"$test_dir/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == api ]]
repo=/repos/owner/private-source
head=$(printf '%040d' 0 | tr 0 a)
next=$(printf '%040d' 0 | tr 0 b)
case "$2" in
    "$repo")
        [[ $# == 2 ]]
        printf '%s\n' '{"private":true}'
        ;;
    /repos/owner/extra-private)
        printf '%s\n' '{"private":true}'
        ;;
    '/repos/owner/extra-private/pulls?state=closed&per_page=100')
        printf '%s' '[]'
        ;;
    "$repo/pulls?state=closed&per_page=100")
        [[ $# == 3 && "$3" == --paginate ]]
        printf '%s' '[{"number":12345,"merged_at":"2026-12-19T21:00:00Z"}][{"number":10,"merged_at":null}]'
        ;;
    "$repo/pulls/12345/commits?per_page=100")
        printf '[{"sha":"%s","commit":{"committer":{"date":"2026-12-19T18:00:00Z"}}}]' "$head"
        printf '[{"sha":"%s","commit":{"committer":{"date":"2026-12-19T20:00:00Z"}}}]' "$next"
        ;;
    "$repo/commits/$next?per_page=100")
        printf '%s' '{"files":[]}'
        printf '%s' '{"files":[{"filename":"boundary.py","patch":"@@ -47 +47 @@\n-old\n+new"}]}'
        ;;
    "$repo/pulls/12345/reviews?per_page=100")
        printf '%s' '[]'
        ;;
    *) exit 1 ;;
esac
SH
chmod 0755 "$test_dir/gh"
PATH="$test_dir:$PATH" python3 "$metrics" --input "$test_dir/github-input.jsonl" \
    --fetch-github --redact-private --output-dir "$test_dir/github-report"
jq -e '.cohort == {"merged_prs":1,"abandoned_prs":1,"total_closed_prs":2} and
    .reviews[0].repo == "private-repo-2" and .reviews[0].findings[0].outcome == "fixed" and
    .reviews[1].repo == "private-repo-1" and .reviews[1].pr == "#<redacted>"' \
    "$test_dir/github-report/metrics.json" >/dev/null

printf 'review metrics tests passed\n'
