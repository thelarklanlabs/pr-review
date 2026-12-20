# AGENTS.md

This public repository owns the automated pull-request review bots and the `bot-review-quorum` check evaluator.

## Rules

1. Run `bash scripts/verify.sh` inside Linux or WSL before you commit.
2. Do not commit `.env` files, `.pem` keys, tokens, or `repo-policy.json`.
3. Keep all files with LF line endings.
4. Keep all skill files under `.claude/skills/`, `.agents/skills/`, and `.gemini/skills/` identical for `pr-review`, `pr-code-review`, and `pr-shepherd`.
5. Do not add `dev-tools` dependencies or install binaries into `~/.local/bin`.

## Key files

- `bin/pr-review-quorum`: Publishes the `bot-review-quorum` check using a 3-of-3 cohort rule.
- `bin/pr-watch`: Finds open pull requests that need review or follow-up by the authenticated account.
- `bin/pr-review-cron`: Runs `bin/pr-watch`, invokes Codex, Claude, or Antigravity, confirms review submission, and emits health alerts.
- `bin/pr-review-update`: Verifies `origin/main` in a temporary export, then fast-forwards the role clone and updates the role crontab.
- `bin/pr-review-health`: Reports the health of one host role. `scripts/check-hosts.sh` runs it on each host.
- `bin/pr-shepherd-preflight`: Runs 5-minute zero-LLM preflight, deterministic actions, worktree reaping, and signed T3 webhook dispatch on `Garage-Oven`.
- `bin/pr-shepherd-verify`: Runs Linux PR checkout verification inside `pr-review-sandbox` via `bin/pr-review-sandbox-run` with a working-tree snapshot.
- `lib/pr-common.sh`: Shared read-only helpers for `gh` timeouts, mode `600`/`400` checks, `$HOME` expansion, HMAC signing, and paginated review-thread GraphQL.
- `scripts/windows-verify-sandbox.ps1`: Runs `controller-*` Windows addon tests under unprivileged local user `pr-shepherd-sandbox` with zero GitHub writes.
- `hosts/*.env` and `install.sh`: Configure non-colliding schedules per host role (`codex`, `claude`, `gemini`, `services`, `shepherd`).
- `hosts/shepherd.env`: Non-secret defaults for the `shepherd` host role on `Garage-Oven`.
- `docs/review-quorum.md`: Runbook for the GitHub App deployment on `services`.
- `docs/recreate.md`: Rebuild the App, the rulesets, and every host from this repository.
- `github/app-manifest.json` and `scripts/create-app.sh`: Create the GitHub App and its private config.
- `github/rulesets/main.json` and `scripts/enroll-repo.sh`: Apply merge settings, bot access, and the ruleset to a repository.
