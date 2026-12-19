#!/usr/bin/env python3
"""Append finding metadata for a confirmed review."""

from datetime import datetime
import json
import os
import re
import stat
import sys


REFERENCE = re.compile(
    r"(?<![\w./\\:-])((?:[\w.-]+/[\w./-]+|[\w.-]+\.[A-Za-z][A-Za-z0-9_.-]*)):([1-9]\d*)\b"
)
NON_BLOCKING = re.compile(
    r"^(?:#{1,4}\s+Non-blocking notes\b|\*{2}Non-blocking notes\*{2}:?$|Non-blocking notes:?$)",
    re.I,
)
ADVISORY = re.compile(r"\b(?:non[- ]blocking|advisory|nits?)\b", re.I)
CATEGORIES = (
    ("security", r"secrets?|tokens?|auth|authn|authz|authentic\w*|authoriz\w*|oauth|injections?|bypass\w*|permissions?|credentials?"),
    ("data_loss", r"data loss|overwrit\w*|corrupt\w*|clobber\w*|delet\w*"),
    ("tests", r"tests?|testing|lint\w*|shellcheck|verify|ci|fixtures?"),
    ("consistency", r"docs?|documentation|readme|specs?|parity|stale"),
)


def extract_findings(review, comments, verdict):
    findings = {}

    def add(severity, path, line, context):
        if not isinstance(path, str) or not path or path.startswith("/") or "\\" in path:
            return
        if any(part in ("", ".", "..") for part in path.split("/")):
            return
        if type(line) is not int or line < 1:
            return
        category = next(
            (name for name, pattern in CATEGORIES if re.search(rf"\b(?:{pattern})\b", context, re.I)),
            "correctness",
        )
        findings.setdefault((severity, path, line), {
            "severity": severity, "category": category, "file": path, "line": line,
        })

    default = "blocking" if verdict == "CHANGES_REQUESTED" else "advisory"
    for comment in comments:
        context = comment.get("body") or ""
        severity = "advisory" if ADVISORY.search(context) else default
        add(severity, comment.get("path"), comment.get("line") or comment.get("original_line"), context)

    severity = default
    for line in (review.get("body") or "").splitlines():
        if NON_BLOCKING.match(line.strip()):
            severity = "advisory"
            continue
        for match in REFERENCE.finditer(line):
            add(severity, match[1], int(match[2]), line)

    return list(findings.values())


def main():
    if len(sys.argv) != 13:
        print("pr-review-cron: invalid telemetry argument count", file=sys.stderr)
        sys.exit(2)
    path, repo, pr, head, mode, round_number, provider, model, effort, verdict, duration, fallback = sys.argv[1:]
    findings = []
    try:
        data = sys.stdin.read().lstrip()
        decoder = json.JSONDecoder()
        review, end = decoder.raw_decode(data)
        comments = json.loads(data[end:])
        findings = extract_findings(review, comments, verdict)
    except (ValueError, AttributeError, TypeError):
        print("pr-review-cron: invalid review metadata for telemetry", file=sys.stderr)

    entry = {
        "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
        "repo": repo,
        "pr": int(pr),
        "head": head,
        "mode": mode,
        "round": int(round_number),
        "provider": provider,
        "model": model,
        "effort": effort,
        "verdict": verdict,
        "duration_s": int(duration),
        "fallback": fallback == "true",
        "findings": findings,
    }
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(path, flags, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as log:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("telemetry path is not a regular file")
        os.fchmod(fd, 0o600)
        log.write(json.dumps(entry, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    try:
        main()
    except OSError:
        sys.exit(1)
