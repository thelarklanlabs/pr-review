#!/usr/bin/env python3
"""Collect private review metadata and classify finding outcomes."""

import argparse
from collections import Counter, defaultdict
from datetime import datetime
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import tempfile


DEFAULT_HOSTS = ("garage-pr-codex", "garage-pr-claude", "garage-pr-gemini")
STATE_DIR = Path.home() / ".local/state/pr-review"
DELTA_MODES = {"delta-re-review", "same-head-followup"}
OUTCOMES = ("fixed", "waived", "abandoned", "unresolved")
HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+\d+(?:,\d+)? @@", re.M)
REPO = re.compile(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+")
SSH_HOST = re.compile(r"(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9][A-Za-z0-9_.:-]*")


def run_command(args, timeout):
    return subprocess.run(args, capture_output=True, text=True, check=True, timeout=timeout).stdout


def read_reviews(inputs, hosts, strict=False):
    for path in inputs:
        yield from parse_jsonl(path.read_text(encoding="utf-8"), str(path), strict=strict)
    succeeded_hosts = 0
    for host in hosts:
        if not SSH_HOST.fullmatch(host):
            raise ValueError("invalid SSH host")
        command = [
            os.environ.get("PR_REVIEW_SSH_BIN", "ssh"),
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", host,
            "if [ -f ~/.local/state/pr-review/reviews.jsonl ]; then cat -- ~/.local/state/pr-review/reviews.jsonl; fi",
        ]
        try:
            output = run_command(command, timeout=30)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
            if strict:
                raise
            print(f"review-metrics: warning: skipping host {host} ({exc})", file=sys.stderr)
            continue
        succeeded_hosts += 1
        yield from parse_jsonl(output, host, strict=strict)
    if hosts and not inputs and succeeded_hosts == 0:
        raise ValueError("all SSH host collections failed")


def parse_jsonl(text, source="input", strict=False):
    for lineno, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            yield json.loads(line)
        except json.JSONDecodeError as exc:
            if strict:
                raise ValueError(f"invalid JSON in {source}:{lineno}: {exc.msg}") from exc
            print(
                f"review-metrics: warning: skipping corrupt JSON line {source}:{lineno}",
                file=sys.stderr,
            )


def github_pages(endpoint):
    data = run_command(["gh", "api", endpoint, "--paginate"], timeout=60)
    # Older gh versions concatenate JSON documents between pages.
    decoder = json.JSONDecoder()
    whitespace = re.compile(r"\s*")
    cursor = whitespace.match(data).end()
    while cursor < len(data):
        page, cursor = decoder.raw_decode(data, cursor)
        yield page
        cursor = whitespace.match(data, cursor).end()


def github_cohort(reviews):
    prs, private = {}, set()
    heads = defaultdict(lambda: defaultdict(set))
    for review in reviews:
        heads[review["repo"].casefold()][review["pr"]].add(review["head"])
    for repo, reviewed in sorted(heads.items()):
        if not REPO.fullmatch(repo) or repo.split("/")[1] in {".", ".."}:
            raise ValueError("invalid repository name in telemetry")
        endpoint = f"/repos/{repo}"
        repo_info = json.loads(run_command(["gh", "api", endpoint], timeout=30))
        if repo_info["private"]:
            private.add(repo)
        for page in github_pages(f"{endpoint}/pulls?state=closed&per_page=100"):
            for pull in page:
                number = pull["number"]
                record = {
                    "repo": repo, "pr": number, "state": "CLOSED",
                    "private": repo_info["private"], "merged_at": pull["merged_at"],
                }
                if pull["merged_at"]:
                    record["state"] = "MERGED"
                    if number in reviewed:
                        load_github_history(endpoint, record, reviewed[number])
                prs[(repo, number)] = record
    return prs, private


def load_github_history(endpoint, record, heads):
    pull = f"{endpoint}/pulls/{record['pr']}"
    commits = []
    seen_review_head = False
    for page in github_pages(f"{pull}/commits?per_page=100"):
        for commit in page:
            sha = commit["sha"]
            if not re.fullmatch(r"[a-fA-F0-9]{40}", sha):
                raise ValueError("invalid GitHub commit SHA")
            entry = {"sha": sha, "committed_at": commit["commit"]["committer"]["date"]}
            if seen_review_head:
                entry["files"] = [
                    file
                    for result in github_pages(f"{endpoint}/commits/{sha}?per_page=100")
                    for file in result["files"]
                ]
            seen_review_head |= sha in heads
            commits.append(entry)
    record["commits"] = commits
    record["approvals"] = [
        {"bot": review["user"]["login"], "submitted_at": review["submitted_at"]}
        for page in github_pages(f"{pull}/reviews?per_page=100")
        for review in page
        if review["state"] == "APPROVED" and review.get("user") and review.get("submitted_at")
    ]


def timestamp(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def bot_matches(identity, provider):
    return identity.casefold() in {provider.casefold(), f"larkbot-{provider}".casefold()}


def is_waived(review, pr):
    events = [
        *pr.get("waivers", []),
        *(event for event in pr.get("quorum_events", []) if event.get("event") == "waived"),
    ]
    return any(
        event.get("head") == review["head"] and bot_matches(event.get("bot", ""), review["provider"])
        for event in events
    )


def later_hunks(review, pr):
    review_time = timestamp(review["ts"])
    cutoffs = [timestamp(pr[key]) for key in ("approved_at", "merged_at") if pr.get(key)]
    for approval in pr.get("approvals", []):
        if bot_matches(approval["bot"], review["provider"]):
            approved = timestamp(approval["submitted_at"])
            if approved >= review_time:
                cutoffs.append(approved)
    cutoff = min(cutoffs, default=None)

    hunks = defaultdict(list)
    seen_review_head = False
    for commit in pr.get("commits", []):
        if commit["sha"] == review["head"]:
            seen_review_head = True
            continue
        if not seen_review_head:
            continue
        if cutoff and commit.get("committed_at") and timestamp(commit["committed_at"]) > cutoff:
            continue
        for file in commit.get("files", []):
            path = file.get("previous_filename") or file["filename"]
            for match in HUNK.finditer(file.get("patch") or ""):
                start = int(match[1])
                length = max(1, int(match[2])) if match[2] is not None else 1
                hunks[path].append((start, start + length - 1))
    return hunks


def pr_state(pr):
    if pr.get("merged") or pr.get("merged_at") or pr.get("state", "").upper() == "MERGED":
        return "merged"
    if pr.get("state", "").upper() == "CLOSED":
        return "abandoned"
    return "open"


def classify(review, pr):
    state = pr_state(pr)
    if state == "abandoned":
        return [{**finding, "outcome": "abandoned"} for finding in review["findings"]]
    if state == "merged" and is_waived(review, pr):
        return [{**finding, "outcome": "waived"} for finding in review["findings"]]
    hunks = later_hunks(review, pr) if state == "merged" else {}
    findings = []
    for finding in review["findings"]:
        line = finding["line"]
        overlap = any(start <= line + 5 and end >= line - 5 for start, end in hunks.get(finding["file"], []))
        findings.append({**finding, "outcome": "fixed" if overlap else "unresolved"})
    return findings


def provider_summary(reviews):
    total = len(reviews)
    delta = sum(review["mode"] in DELTA_MODES for review in reviews)
    findings = [finding for review in reviews for finding in review["findings"]]
    outcomes = Counter(finding["outcome"] for finding in findings)
    return {
        "total_reviews": total,
        "first_pass": total - delta,
        "delta": delta,
        "changes_requested_rate": sum(review["verdict"] == "CHANGES_REQUESTED" for review in reviews) / total,
        "approval_rate": sum(review["verdict"] == "APPROVED" for review in reviews) / total,
        "fallback_count": sum(review["fallback"] for review in reviews),
        "median_duration_s": median(review["duration_s"] for review in reviews),
        "finding_outcomes": {outcome: outcomes[outcome] for outcome in OUTCOMES},
        "buried_advisory": sum(
            finding["severity"] == "advisory"
            and (finding["category"] in {"security", "data_loss"} or finding["outcome"] == "fixed")
            for finding in findings
        ),
    }


def build_report(reviews, prs, aliases):
    by_provider = defaultdict(list)
    exported = []
    for review in reviews:
        repo, number = review["repo"], review["pr"]
        repo_key = repo.casefold()
        findings = classify(review, prs.get((repo_key, number), {}))
        row = {
            **review, "repo": aliases.get(repo_key, repo),
            "pr": "#<redacted>" if repo_key in aliases else number,
            "findings": findings,
        }
        exported.append(row)
        by_provider[review["provider"]].append(row)
    cohorts = Counter(map(pr_state, prs.values()))
    return {
        "cohort": {
            "merged_prs": cohorts["merged"],
            "abandoned_prs": cohorts["abandoned"],
            "total_closed_prs": cohorts["merged"] + cohorts["abandoned"],
        },
        "providers": {name: provider_summary(rows) for name, rows in sorted(by_provider.items())},
        "reviews": exported,
    }


def markdown_cell(value):
    text = str(value).replace("|", "\\|").replace("\n", " ").replace("\r", " ")
    return text.replace("<", "&lt;").replace(">", "&gt;")


def markdown(report):
    cohort = report["cohort"]
    lines = [
        "# Private review metrics", "",
        f"Closed PRs: {cohort['total_closed_prs']} ({cohort['merged_prs']} merged, "
        f"{cohort['abandoned_prs']} abandoned).", "",
        "| Provider | Reviews | First pass | Delta | Changes requested | Approved | Fallbacks | "
        "Median seconds | Fixed | Waived | Abandoned | Unresolved | Buried advisory |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for provider, values in report["providers"].items():
        cells = [
            provider, values["total_reviews"], values["first_pass"], values["delta"],
            f"{values['changes_requested_rate']:.1%}", f"{values['approval_rate']:.1%}",
            values["fallback_count"], values["median_duration_s"],
            *(values["finding_outcomes"][outcome] for outcome in OUTCOMES),
            values["buried_advisory"],
        ]
        lines.append("| " + " | ".join(map(markdown_cell, cells)) + " |")
    lines.extend(["", "## Reviews", "", "| Repository | PR | Provider | Mode | Verdict | Findings |",
                  "| --- | --- | --- | --- | --- | ---: |"])
    for review in report["reviews"]:
        pr = f"#{review['pr']}" if isinstance(review["pr"], int) else review["pr"]
        cells = [
            review["repo"], pr, review["provider"], review["mode"],
            review["verdict"], len(review["findings"]),
        ]
        lines.append("| " + " | ".join(map(markdown_cell, cells)) + " |")
    return "\n".join(lines) + "\n"


def check_output_dir(directory, allow_repo_output):
    if allow_repo_output:
        return
    for parent in (directory, *directory.parents):
        marker = parent / ".git"
        if marker.exists() or marker.is_symlink():
            raise ValueError("refusing to write inside a Git working tree; use --allow-repo-output to override")
    existing = next(parent for parent in (directory, *directory.parents) if parent.is_dir())
    result = subprocess.run(
        ["git", "-C", str(existing), "rev-parse", "--is-inside-work-tree"],
        capture_output=True, text=True, timeout=10,
    )
    if result.returncode == 0 and result.stdout.strip() == "true":
        raise ValueError("refusing to write inside a Git working tree; use --allow-repo-output to override")


def write_private(directory, name, content):
    output = tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=directory, delete=False)
    temp_path = Path(output.name)
    try:
        with output:
            os.fchmod(output.fileno(), 0o600)
            output.write(content)
        temp_path.replace(directory / name)
    finally:
        temp_path.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", action="append", type=Path, default=[], metavar="PATH")
    parser.add_argument("--ssh-host", action="append", default=[], metavar="HOST")
    parser.add_argument("--pr-data", type=Path)
    parser.add_argument("--fetch-github", action="store_true")
    parser.add_argument("--private-repo", action="append", default=[], metavar="OWNER/REPO")
    parser.add_argument("--redact-private", action="store_true")
    parser.add_argument("--output-dir", type=Path, default=STATE_DIR / "metrics")
    parser.add_argument("--allow-repo-output", action="store_true")
    parser.add_argument("--strict", action="store_true")
    parser.add_argument("--format", choices=("json", "markdown", "both"), default="both")
    args = parser.parse_args()

    try:
        directory = args.output_dir.expanduser().resolve()
        check_output_dir(directory, args.allow_repo_output)
        hosts = args.ssh_host or (() if args.input else DEFAULT_HOSTS)
        reviews = list(read_reviews(args.input, hosts, strict=args.strict))
        prs = {}
        private = {repo.casefold() for repo in args.private_repo}
        if args.pr_data:
            metadata = json.loads(args.pr_data.read_text(encoding="utf-8"))
            prs = {(pr["repo"].casefold(), pr["pr"]): pr for pr in metadata["prs"]}
            private.update(repo for (repo, _), pr in prs.items() if pr.get("private"))
        elif args.fetch_github:
            prs, github_private = github_cohort(reviews)
            private.update(github_private)
        aliases = {}
        if args.redact_private:
            aliases = {repo: f"private-repo-{n}" for n, repo in enumerate(sorted(private), 1)}
        report = build_report(reviews, prs, aliases)

        os.umask(0o077)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(directory, 0o700)
        if args.format in {"json", "both"}:
            write_private(directory, "metrics.json", json.dumps(report, indent=2) + "\n")
        if args.format in {"markdown", "both"}:
            write_private(directory, "metrics.md", markdown(report))
    except subprocess.TimeoutExpired:
        parser.exit(1, "review-metrics: a collection command timed out\n")
    except subprocess.CalledProcessError as exc:
        parser.exit(1, f"review-metrics: a collection command failed (exit {exc.returncode})\n")
    except (OSError, ValueError, TypeError, KeyError) as exc:
        parser.exit(1, f"review-metrics: {exc}\n")


if __name__ == "__main__":
    main()
