# Hardened personal-repository automatic merge

GitHub performs an automatic squash merge only after native repository rules and `bot-review-quorum` both pass.
The GitHub App enables and disables auto-merge through GitHub.
The GitHub App never calls a direct-merge endpoint and never checks out or executes pull-request code.

## Cohort quorum

Configure the owner ID and three bot IDs in private deployment configuration on `services`.

- An owner-authored pull request requires exact-head `APPROVED` reviews from all three configured bots.
- A bot-authored pull request requires exact-head `APPROVED` reviews from both other configured bots and the owner.
- Author self-approvals and approvals from outside accounts do not count.
- Drafts, wrong base branches, stale approvals, change requests, API errors, and shared head commits can block quorum.

The native ruleset requires two approvals and the separate `bot-review-quorum` check.
The owner can waive one bot with `/quorum waive <bot> <sha> <reason>` when two eligible reviewers approve the current head.
The owner must still approve bot-authored pull requests.
Any active change request from an eligible reviewer blocks the waiver.

## Trusted App boundary

The private `thelarklan-bot-review-quorum` App receives only:

- metadata read;
- pull requests read and write (solely to inspect reviews and enable or disable auto-merge); and
- checks read and write (solely to publish `bot-review-quorum`).

Keep account IDs, `repo-policy.json`, the `.pem` private key, and `pr-review-quorum.env` outside the repository with mode `600`.

## Auto-merge reconciliation

With `QUORUM_AUTO_MERGE=1` and the repository set to `"auto_merge": true` in `repo-policy.json`, a passing check arms GitHub squash auto-merge.
A failing check disarms an existing auto-merge request.
When reconciliation is enabled, setting repository policy to `auto_merge: false` disarms an existing request.
Omitting a repository from the policy has the same effect.
Before arming, the evaluator fetches the pull request and reviews again.
A changed head or lost quorum stops arming.

On private repositories under GitHub Free, the check is advisory and auto-merge should stay disabled.
The 15-minute audit records non-quorum merges in the private `quorum-events.jsonl` log.
