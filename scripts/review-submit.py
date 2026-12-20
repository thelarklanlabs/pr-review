#!/usr/bin/env python3
"""Validate a verdict from provider stdout and render a GitHub review."""

import argparse
import json
import os
from pathlib import Path
import re
import stat
import sys


SHA = re.compile(r"[0-9a-fA-F]{40}")
FENCE = re.compile(r"\x60{3}(?:json)?[ \t]*\r?\n(.*?)\r?\n\x60{3}", re.DOTALL)
FINDING_KEYS = ("severity", "category", "file", "line")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, f"duplicate JSON field {key!r}")
        obj[key] = value
    return obj


def reject_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def parse_object(text):
    obj = json.loads(text, object_pairs_hook=unique_object, parse_constant=reject_constant)
    require(isinstance(obj, dict), "expected a JSON object")
    return obj


def parse_events(stdout):
    for line in stdout.splitlines():
        if line.strip():
            yield parse_object(line)


def extract_verdict(provider, stdout):
    if provider == "codex":
        message = None
        for event in parse_events(stdout):
            item = event.get("item")
            if (event.get("type") == "item.completed" and isinstance(item, dict)
                    and item.get("type") in ("agent_message", "assistant_message")
                    and isinstance(item.get("text"), str)):
                message = item["text"]
        require(message is not None, "no completed assistant message")
    elif provider == "claude":
        try:
            result = parse_object(stdout)
        except json.JSONDecodeError:
            result = {}
            for result in parse_events(stdout):
                pass
        require(result.get("type") == "result" and result.get("subtype") == "success"
                and result.get("is_error") is not True, "expected a successful Claude result")
        structured = result.get("structured_output")
        message = structured if isinstance(structured, dict) else result.get("result")
    else:
        result = parse_object(stdout)
        if provider == "agy":
            status = result.get("status")
            require(isinstance(status, str) and status.upper() == "SUCCESS",
                    "expected a successful Antigravity result")
        else:
            require("error" not in result, "Gemini result contains an error")
        message = result.get("response")

    if isinstance(message, dict):
        return message
    require(isinstance(message, str), "expected an assistant verdict")
    text = message.strip()
    fence = FENCE.fullmatch(text)
    return parse_object(fence[1] if fence else text)


def validate_finding(finding, index):
    label = f"findings[{index}]"
    require(isinstance(finding, dict), f"{label} must be an object")
    severity = finding.get("severity")
    require(severity in ("blocking", "advisory"), f"{label}.severity is invalid")
    require(finding.get("category") in ("security", "data_loss", "correctness", "tests", "consistency"),
            f"{label}.category is invalid")
    path = finding.get("file")
    require(isinstance(path, str) and path.strip() and "\\" not in path
            and all(part not in ("", ".", "..") for part in path.split("/")),
            f"{label}.file must be a relative file path")
    line = finding.get("line")
    require(type(line) is int and line >= 1, f"{label}.line must be a positive integer")
    for key in ("trigger", "impact"):
        value = finding.get(key)
        require(isinstance(value, str) and (severity == "advisory" or value.strip()),
                f"{label}.{key} must be a string and cannot be blank for a blocking finding")
    pre_existing = finding.get("pre_existing")
    require(isinstance(pre_existing, bool), f"{label}.pre_existing must be a boolean")
    require(severity != "blocking" or not pre_existing, f"{label} cannot block on a pre-existing defect")


def validate(verdict, expected_head, review_mode):
    head = verdict.get("head_sha")
    require(isinstance(head, str) and SHA.fullmatch(head) and head.lower() == expected_head.lower(),
            "head_sha does not match the expected head")
    event = verdict.get("event")
    require(event in ("APPROVE", "REQUEST_CHANGES", "COMMENT"), "invalid event")
    require(event != "COMMENT" or review_mode == "same-head-followup",
            "COMMENT requires same-head-followup")
    summary = verdict.get("summary")
    require(isinstance(summary, str) and summary.strip(), "summary must be a non-empty string")
    findings = verdict.get("findings")
    require(isinstance(findings, list), "findings must be an array")
    for index, finding in enumerate(findings):
        validate_finding(finding, index)
    has_blocking = any(finding["severity"] == "blocking" for finding in findings)
    require(event != "APPROVE" or not has_blocking, "APPROVE cannot have blocking findings")
    require(event != "REQUEST_CHANGES" or has_blocking, "REQUEST_CHANGES requires a blocking finding")


def render(verdict, marker):
    sections = [verdict["summary"].strip()]
    for severity, heading in (("blocking", "Blocking findings"), ("advisory", "Non-blocking notes")):
        lines = []
        for finding in verdict["findings"]:
            if finding["severity"] != severity:
                continue
            bullet = f"{len(lines) + 1}." if severity == "blocking" else "-"
            tag = " (pre-existing)" if finding["pre_existing"] else ""
            reference = f'{finding["file"]}:{finding["line"]}'
            line = f'{bullet} {reference} ({finding["category"]}){tag}'
            for key in ("trigger", "impact"):
                if finding[key].strip():
                    line += f" — {key.capitalize()}: {finding[key].strip()}"
            lines.append(line)
        if lines:
            sections.append(f"### {heading}\n\n" + "\n".join(lines))
    sections.append(marker)
    return "\n\n".join(sections)


def write_private_json(path, value):
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(path, flags, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("output path is not a regular file")
        os.fchmod(fd, 0o600)
        output.truncate(0)
        json.dump(value, output, separators=(",", ":"))
        output.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", required=True, choices=("codex", "claude", "agy", "gemini"))
    parser.add_argument("--expected-head", required=True)
    parser.add_argument("--review-mode", required=True)
    parser.add_argument("--marker", required=True)
    parser.add_argument("--input", required=True, type=Path)
    parser.add_argument("--payload-out", required=True, type=Path)
    parser.add_argument("--findings-out", type=Path)
    args = parser.parse_args()
    try:
        require(SHA.fullmatch(args.expected_head), "expected-head must be a 40-digit hex SHA")
        require(args.marker.strip() and args.marker.splitlines() == [args.marker],
                "marker must be one non-empty line")
        verdict = extract_verdict(args.provider, args.input.read_text(encoding="utf-8"))
        validate(verdict, args.expected_head, args.review_mode)
        payload = dict(commit_id=args.expected_head, event=verdict["event"], body=render(verdict, args.marker))
        if args.findings_out:
            findings = [{key: finding[key] for key in FINDING_KEYS} for finding in verdict["findings"]]
            write_private_json(args.findings_out, findings)
        write_private_json(args.payload_out, payload)
    except (OSError, ValueError, RecursionError) as error:
        print(f"review-submit: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
