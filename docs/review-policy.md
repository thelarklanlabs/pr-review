# Repository review policy

Human owner: `@thelarklan`

## Quorum and approvals

The `bot-review-quorum` check normally requires three approvals on the current head commit:

- Owner-authored pull requests require approvals from all three bots.
- Bot-authored pull requests require approvals from the owner and both other bots.

The owner can waive one eligible bot with an issue comment.

```text
/quorum waive <bot> <sha> <reason>
```

Use the bot login, 7 to 40 hexadecimal characters from the current head SHA, and a reason.
Two eligible reviewers must approve the current head.
An active change request from any eligible reviewer blocks a waiver.
The owner must approve every bot-authored pull request.
Update the waiver after a push if the head SHA prefix changes.

## Ruleset enforcement

The default branch `main` enforces an active ruleset with no bypass actors:

- Pull requests required, `required_approving_review_count: 2`, squash merge only.
- Stale reviews dismissed on push, last-push approval required, conversation resolution required, and strict branch currency required.
- Required checks: `bot-review-quorum` (App ID `5877283`) and `verify` (`.github/workflows/ci.yml`).
- The ruleset leaves native code owner review disabled. The quorum check requires owner approval on every bot-authored pull request.
- GitHub Free enforces rulesets on public repositories. On private repositories, the quorum check is advisory.
- The evaluator audits merges every 15 minutes. It records non-quorum merges in the private `quorum-events.jsonl` log.

## Verification

Run the complete local verification suite before pushing:

```bash
bash scripts/verify.sh
git diff --check
```

Manual checks follow [human-verification.md](human-verification.md).
Do not bypass repository rules or merge directly without passing checks.
