#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
python3 - "$project_dir/scripts/review-submit.py" <<'PY'
import copy
import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

head = "a" * 40
marker = "_reviewed with: claude (model: opus, reasoning: medium)_"
advisory = dict(severity="advisory", category="consistency", file="docs/guide.md",
                line=7, trigger="", impact="Stale instructions", pre_existing=True)
blocking = dict(severity="blocking", category="correctness", file="app.py",
                line=42, trigger="Open the view", impact="The view crashes", pre_existing=False)
approve = dict(head_sha=head, event="APPROVE", summary="Review summary", findings=[advisory])
changes = dict(approve, event="REQUEST_CHANGES", findings=[blocking, advisory])


def codex(verdict, kind="agent_message"):
    return json.dumps(dict(type="item.completed", item=dict(type=kind, text=json.dumps(verdict))))


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    source = root / "provider.out"
    payload = root / "payload"
    findings = root / "findings"
    scratch = root / "scratch"
    scratch.mkdir()
    (scratch / "review.json").write_text(json.dumps(approve))

    def check(provider, stdout, expected=None, mode="first-pass"):
        source.write_text(stdout)
        for path in (payload, findings):
            path.unlink(missing_ok=True)
        result = subprocess.run(
            [sys.executable, sys.argv[1], "--provider", provider, "--expected-head", head,
             "--review-mode", mode, "--marker", marker, "--input", str(source),
             "--payload-out", str(payload), "--findings-out", str(findings)],
            cwd=scratch, capture_output=True, text=True,
        )
        if expected is None:
            assert result.returncode != 0 and result.stderr.startswith("review-submit:"), result
            assert not payload.exists() and not findings.exists()
            return
        assert result.returncode == 0, result.stderr
        review = json.loads(payload.read_text())
        assert review["commit_id"] == head and review["event"] == expected["event"], review
        assert review["body"].startswith(expected["summary"] + "\n"), review
        assert review["body"].splitlines()[-1] == marker, review
        assert json.loads(findings.read_text()) == [
            {key: finding[key] for key in ("severity", "category", "file", "line")}
            for finding in expected["findings"]
        ]
        for path in (payload, findings):
            assert stat.S_IMODE(path.stat().st_mode) == 0o600
        return review["body"]

    check("codex", codex(changes) + "\n" + codex(approve, "assistant_message")
          + "\n" + codex(changes, "command_execution"), approve)
    claude = dict(type="result", subtype="success", is_error=False)
    fenced = "\x60\x60\x60json\n" + json.dumps(approve) + "\n\x60\x60\x60"
    check("claude", json.dumps(dict(claude, result=fenced)), approve)
    check("claude", '{"type":"start"}\n' + json.dumps(dict(claude, structured_output=approve)), approve)
    check("agy", json.dumps(dict(status="success", response=json.dumps(approve))), approve)
    check("gemini", json.dumps(dict(response=approve)), approve)

    check("codex", codex(approve, "command_execution"))
    check("codex", "")
    check("claude", json.dumps(dict(claude, result="Prose " + json.dumps(approve))))
    check("claude", json.dumps(dict(claude, is_error=True, structured_output=approve)))
    check("agy", json.dumps(dict(status="ERROR", response=approve)))
    check("gemini", json.dumps(dict(error=None, response=approve)))
    check("gemini", '{"response":' + json.dumps(approve) + ',"metadata":NaN}')
    duplicate_event = json.dumps(approve).replace('"event":', '"event":"REQUEST_CHANGES","event":')
    check("gemini", json.dumps(dict(response=duplicate_event)))
    check("codex", codex(dict(approve, head_sha="b" * 40)))
    for key in ("trigger", "impact", "pre_existing"):
        invalid = copy.deepcopy(changes)
        del invalid["findings"][0][key]
        check("codex", codex(invalid))
    for field, value in (("trigger", " "), ("impact", ""), ("pre_existing", True),
                         ("file", "../app.py"), ("file", "app.py\n### fake"), ("line", True)):
        check("codex", codex(dict(changes, findings=[dict(blocking, **{field: value})])))
    check("codex", codex(dict(changes, event="APPROVE")))
    check("codex", codex(dict(changes, event="COMMENT")), mode="same-head-followup")
    check("codex", codex(dict(approve, event="REQUEST_CHANGES")))
    comment = dict(approve, event="COMMENT")
    check("codex", codex(comment))
    check("codex", codex(comment), comment, mode="same-head-followup")

    body = check("gemini", json.dumps(dict(response=changes)), changes)
    assert "### Blocking findings\n\n1. " in body and "app.py:42" in body, body
    assert "correctness" in body and "Trigger: Open the view" in body, body
    assert "Impact: The view crashes" in body, body
    assert "### Non-blocking notes\n\n- " in body and "docs/guide.md:7" in body, body
    assert "consistency" in body and "(pre-existing)" in body and "Stale instructions" in body, body
PY
printf 'review submission tests passed\n'
