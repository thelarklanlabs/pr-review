# Bot review quorum

`pr-review-quorum` is a polling evaluator for the private `thelarklan-bot-review-quorum` GitHub App.
It never checks out pull-request code, pushes, approves, directly merges, or changes repository settings.
Its installation permissions cover metadata read, pull requests read and write, and checks read and write.
Pull-request write exists only to enable or disable GitHub auto-merge.

For each open pull request in a repository whose owner is listed in `QUORUM_REPOSITORY_OWNER_IDS`, the evaluator publishes `bot-review-quorum` on the exact head.
`QUORUM_OWNER_ID` is the human approver. The two settings are separate, so an organization can own the repositories.
Run one evaluator pass for each App installation. `QUORUM_CONFIG_FILES` in `hosts/services.env` lists one config file for each installation.
To create a new App and its config, see [recreate.md](recreate.md).
Pass `--force` to `scripts/create-app.sh exchange` or `scripts/create-app.sh config` to replace an existing key or config file.
The trusted cohort has four accounts: `thelarklan`, `larkbot-codex`, `larkbot-claude`, and `larkbot-gemini`.

- For a pull request authored by `thelarklan`, all three bot accounts must have a latest decisive `APPROVED` review on that exact head.
- For a pull request authored by one of the three bot accounts, both other bot accounts and `thelarklan` must have a latest decisive `APPROVED` review on that exact head.

Approvals by the author or any account outside the cohort never count.
Outside authors, drafts, other base branches, stale approvals, dismissals, change requests, API errors, and mid-poll head changes fail.
Open pull requests that share a head commit fail the check.
With reconciliation enabled, success arms squash auto-merge and failure disarms an existing request.
Setting repository policy to `auto_merge: false` disarms an existing request.

### Owner waivers

On an issue comment line, enter `/quorum waive <bot> <sha> <reason>`.
Use `larkbot-codex`, `larkbot-claude`, or `larkbot-gemini`.
Use 7 to 40 hexadecimal characters from the current head SHA.
The evaluator checks the owner account ID and requires a reason.

- For an owner-authored pull request, two bots must approve the head. The waiver covers the third bot.
- For a bot-authored pull request, the owner and one other bot must approve the head. The waiver covers the remaining bot.
- An active change request from any eligible reviewer blocks the waiver.
- A waiver applies only while the SHA prefix matches the head.

The evaluator reads issue comments only when the pull request and its reviews qualify for a waiver.
Set `QUORUM_BOT_LOGINS` to match the order of `QUORUM_BOT_IDS` if your deployment uses a different order.

## Trusted deployment configuration

Download a private key from the GitHub App settings and store it outside every repository.
On the `services` WSL distribution:

```bash
install -d -m 700 "$HOME/.config/pr-review"
install -m 600 /mnt/c/Users/CHANGE_ME/Downloads/thelarklan-bot-review-quorum.pem \
  "$HOME/.config/pr-review/thelarklan-bot-review-quorum.pem"
```

Copy `pr-review-quorum.env.example` to `~/.config/pr-review/pr-review-quorum.env` with mode `600`:

```bash
QUORUM_APP_ID=4752010
QUORUM_INSTALLATION_ID=157289427
QUORUM_OWNER_ID=166922787
QUORUM_REPOSITORY_OWNER_IDS=166922787
QUORUM_BOT_IDS=270192887,104110997,320627233
QUORUM_PRIVATE_KEY_FILE="$HOME/.config/pr-review/thelarklan-bot-review-quorum.pem"
QUORUM_REPO_POLICY_FILE="$HOME/.config/pr-review/repo-policy.json"
QUORUM_AUTO_MERGE=0
```

Create `~/.config/pr-review/repo-policy.json` with mode `600` using `repo-policy.example.json` as a template.
Keep the live `repo-policy.json` outside Git so private repository names stay local to `services`.
Repositories omitted from `repo-policy.json` default to `auto_merge: false`.

Enforce mode `600` on all local configuration and key files:

```bash
chmod 600 "$HOME/.config/pr-review/pr-review-quorum.env" \
  "$HOME/.config/pr-review/repo-policy.json" \
  "$HOME/.config/pr-review/thelarklan-bot-review-quorum.pem"
```

The immutable account-ID mapping is:

| Account | GitHub ID |
| --- | ---: |
| `thelarklan` | `166922787` |
| `larkbot-codex` | `270192887` |
| `larkbot-claude` | `104110997` |
| `larkbot-gemini` | `320627233` |
| `thelarklanlabs` (organization) | `323226749` |

Run `bin/pr-review-quorum` directly from `~/projects/repos/pr-review`; never copy it to `~/.local/bin`.
Run one foreground audit before installing the schedule:

```bash
QUORUM_CONFIG_FILE="$HOME/.config/pr-review/pr-review-quorum.env" \
  QUORUM_LOG_UNCHANGED=1 \
  "$HOME/projects/repos/pr-review/bin/pr-review-quorum"
```

By default (`QUORUM_LOG_UNCHANGED=0`), the evaluator prints a JSON line only when a check run or auto-merge state changes.
After verifying behavior, run `bash ~/projects/repos/pr-review/install.sh --role services` to schedule minute polls and hourly updates.

## Private state and audit

Every 15 minutes, the evaluator checks recent merges against the reviews and waivers available at merge time.
It records owner waivers and non-quorum merges in `quorum-events.jsonl`.
It stores the audit position in `audit-cursor.json`.
Both files use mode `600` in `$XDG_STATE_HOME/pr-review-quorum`, which defaults to `~/.local/state/pr-review-quorum`.
Set `QUORUM_STATE_DIR` to use another directory.
Set `QUORUM_AUDIT_INTERVAL_SECONDS=0` to disable the merge audit.
On its first run, the audit starts at the current time unless you set `QUORUM_AUDIT_INITIAL_SINCE` to a UTC timestamp.
GitHub exposes current review and comment state. The audit cannot reconstruct deleted comments or past dismissal times.

The evaluator skips archived repositories.
It uses conditional requests for open pull requests and review pages.
Set `QUORUM_ETAG_CACHE=0` to disable this cache.

## Repository ruleset

Run `scripts/enroll-repo.sh OWNER/REPO --app-id APP_ID` to write this ruleset from `github/rulesets/main.json`.
For each public repository where rulesets are available, the script configures an active default-branch ruleset with no bypass actors that:

- requires pull requests and two native approvals;
- keeps `require_code_owner_review` disabled when `@thelarklan` is the sole human owner (so `@thelarklan` pull requests are not blocked);
- dismisses stale approvals and requires approval of the latest reviewable push;
- requires all conversations to be resolved and the branch to be current before merging;
- requires `bot-review-quorum` from the App given by `--app-id`, and the CI checks given by `--check`; and
- permits squash merge only.

The separate quorum check normally requires three approvals on the current head and applies the owner waiver rules above.
On private repositories under GitHub Free, rulesets are unavailable.
Keep `auto_merge: false` for private repositories and treat `bot-review-quorum` as an advisory manual merge gate.
