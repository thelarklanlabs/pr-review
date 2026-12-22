# pr-review

Automated pull-request reviewers (`codex`, `claude`, `gemini`) and the 3-of-3 `bot-review-quorum` GitHub App check evaluator.

## Quorum policy

The cohort contains four accounts: `thelarklan`, `larkbot-codex`, `larkbot-claude`, and `larkbot-gemini`.

- A pull request from `thelarklan` passes when all three bots approve the exact head commit.
- A pull request from a bot passes when both other bots and `thelarklan` approve the exact head commit.

## Repository layout

- `bin/pr-review-quorum`: Evaluates open pull requests, publishes `bot-review-quorum`, and optionally reconciles squash auto-merge.
- `bin/pr-watch`: Queries open pull requests awaiting review, readiness follow-ups, or conversation replies.
- `bin/pr-review-cron`: Invokes the configured AI reviewer CLI, verifies review posting, and manages health alert issues.
- `bin/pr-review-proxy`: Localhost reverse proxy for API-key injection and read-only PyPI and npm caching.
- `bin/pr-review-sandbox-run`: Runs a sandboxed provider with a stripped environment inside a disposable copy.
- `bin/pr-review-update`: Fast-forwards the repository clone from `origin/main` and runs verification.
- `bin/pr-review-health`: Reports the health of one host role. It only reads state.
- `bin/pr-shepherd-preflight`: Polls `bot-shepherd` pull requests every 5 minutes without LLM tokens, executes deterministic label/thread actions, reaps closed worktrees, and dispatches per-PR T3 threads via the local `t3` CLI.
- `bin/pr-shepherd-verify`: Executes Linux PR verification commands inside `pr-review-sandbox` using a working-tree snapshot without mutating `HEAD` or the Git index.
- `lib/pr-common.sh`: Shared read-only helpers for timeout-bounded `gh` calls, secret-file mode checks, `$HOME` expansion, and paginated review-thread GraphQL.
- `hosts/`: Per-role environment configuration (`codex`, `claude`, `gemini`, `services`, `shepherd`).
- `install.sh`: Prepares directories and installs the managed crontab block for a selected role.
- `github/`: The GitHub App manifest and the repository ruleset template.
- `scripts/create-app.sh`: Creates the GitHub App from the manifest and writes its private config.
- `scripts/enroll-repo.sh`: Applies merge settings, bot access, and the ruleset to one repository.
- `scripts/setup-sandbox.sh`: Provisions sandbox users, narrow `sudoers`, and loopback-only egress rules on a bot or shepherd host.
- `scripts/windows-verify-sandbox.ps1`: Runs allowlisted `controller-*` tests under the unprivileged `pr-shepherd-sandbox` Windows account with zero GitHub writes.
- `scripts/check-hosts.sh`: Runs `bin/pr-review-health` on each host (Proxmox SSH by default, or WSL) and lists open `[bot-health]` issues.
- `docs/recreate.md`: Rebuilds the whole system from this repository.
- `docs/pr-shepherd.md`: Setup and operations runbook for the `shepherd` role on `Garage-Oven` (`CT 102`) and `home-oven`.

## Install a host role

Clone this repository into `~/projects/repos/pr-review`, run verification, and install the role schedule:

```bash
git clone https://github.com/thelarklanlabs/pr-review.git ~/projects/repos/pr-review
cd ~/projects/repos/pr-review
bash scripts/verify.sh
bash install.sh --role codex   # or claude, gemini, services
```

For the `shepherd` role on `Garage-Oven` (`CT 102`), clone into the role-owned path `~/.local/share/pr-shepherd/repo` and follow [docs/pr-shepherd.md](docs/pr-shepherd.md) instead of `~/projects/repos/pr-review`.

Cron jobs execute directly from the clone instead of copying binaries to `~/.local/bin`.
Each bot reviewer runs each minute. Its lock skips a run while the previous review is still going.

Review is opt-in. The bots review only pull requests with the label `bot-review` (`PR_REVIEW_LABEL` in `hosts/*.env`).
To request review, run `gh api -X POST /repos/OWNER/REPO/issues/NUMBER/labels -f 'labels[]=bot-review'`.
Use the REST endpoint instead of `gh pr edit --add-label`, which fails on `gh` `2.46.0` after GitHub removed `projectCards`.
Add the label when the pull request is ready.
With `PR_REVIEW_COHORT` set, tiered re-reviews defer previously approved bots while another bot has `CHANGES_REQUESTED`.
Once no bot requests changes, previously approved bots wake on the next poll for one final delta sign-off review.
Comment `@<bot> review` or `/review <bot>` to wake a deferred bot immediately.
Review commands and replies in a bot's review threads count only from a trusted commenter.
A trusted commenter has the GitHub author association `OWNER`, `MEMBER`, or `COLLABORATOR`.
Set `PR_WATCH_TRUSTED_ASSOCIATIONS` to change the list.
Comments from other accounts never start a bot run.
On a repository with a ruleset, a pull request without the label stays blocked, because `bot-review-quorum` needs the approvals.

Each bot host maintains a bare repository cache under `~/.local/share/pr-review/work/repos/` and one detached worktree per active pull request under `~/.local/share/pr-review/work/prs/`.
`bin/pr-review-cron` updates the worktree to the exact head commit, passes the incremental diff range (`<prior_sha>..HEAD`) when available, and inlines the `pr-code-review` skill.
Each provider gets a `CARGO_TARGET_DIR` inside its scratch directory, so build output does not go to `/tmp`.
After each review, `bin/pr-review-cron` empties the scratch directory and removes untracked files from the worktree.
The hourly cleanup pass does the same for idle open pull requests, and removes the worktrees of closed and merged pull requests.
When upgrading an older host that has ad-hoc clones directly under `~/.local/share/pr-review/work/`, remove those legacy directories manually after verifying the new layout.
All roles run `bin/pr-review-update` hourly at minute `19` (`19 * * * *`).
The updater shares the review lock and waits up to 50 minutes for a running review to finish.
It verifies each new commit in a temporary export before it moves the live clone.
A failed verification leaves the live clone and crontab unchanged.

## Check host health

`scripts/check-hosts.sh` defaults to SSH (`--transport ssh`) targeting Proxmox hosts `garage-pr-services`, `garage-pr-codex`, `garage-pr-claude`, and `garage-pr-gemini`.
Pass `shepherd` explicitly (`bash scripts/check-hosts.sh shepherd`) to check `Garage-Oven` (`garage-t3`, `CT 102`).
Pass `--transport wsl` (or set `PR_REVIEW_HOST_TRANSPORT=wsl`) to check WSL distributions instead.

```bash
bash scripts/check-hosts.sh                                             # SSH: garage-pr-{services,codex,claude,gemini}
bash scripts/check-hosts.sh shepherd                                    # SSH: garage-t3 (CT 102)
bash scripts/check-hosts.sh --transport wsl codex=other-distro --no-latest
bash scripts/check-hosts.sh --check-ruleset thelarklanlabs/pr-review:5877283 codex
```

Each host runs the `bin/pr-review-health` copy from your clone, so a host with an old clone still gets the current checks.
On one host, run `bin/pr-review-health`. It finds the role in the crontab, or you can give `--role ROLE`.

Each line starts with `OK`, `WARN`, or `FAIL`. The command exits `1` when a line is `FAIL` or a `[bot-health]` issue is open.

| Check | Roles | What it reports |
| --- | --- | --- |
| `clone` | all | The clone commit compared with `main`, the branch, and local changes. |
| `crontab` | all | The `pr-review` block compared with `install.sh --print-crontab`, and old review entries. |
| `updater` | all | The last result of `bin/pr-review-update`, active process liveness, and a run in the last 2 hours. |
| `runner` | bots | The age of the current review, a log write in the last 10 minutes outside a review, and the counts of the last run. |
| `failures` | bots | Paused and retrying pull requests in `provider-failures`. |
| `github` | bots, `shepherd` | The `gh` login compared with the bot account or `PR_SHEPHERD_ACCOUNT` (`thelarklan`). |
| `cli` | bots | The AI CLI version compared with the latest npm release. `agy` has no release feed. |
| `tools` | bots | Required core tools and optional reproduction tools (`pytest`, `node`, `npm`, `pwsh`) on the review `PATH`. |
| `sandbox` | bots, `shepherd` | Sandbox user, mode-`0440` `sudoers`, and active loopback-only egress firewall (unconditional for `shepherd`; when configured or `--check-sandbox` for bots). |
| `config` | `services`, `shepherd` | Each quorum config or `~/.config/pr-shepherd/shepherd.env` exists with mode `600` or `400`. It does not read the file. |
| `quorum` | `services` | The exit status and age of the last poll of each App installation, from its `.status` file. |
| `preflight` | `shepherd` | Freshness (`<= 15m`) and state (`OK`, `WARN` on `RATE_LIMITED`, or `FAIL`) from `preflight.status`. |
| `locks` | `shepherd` | Warns if any per-PR lock directory under `~/.local/state/pr-shepherd/locks/` is older than 60 minutes. |
| `ruleset` | optional | Live `main protection` ruleset drift against `github/rulesets/main.json` when `--check-ruleset` or `PR_REVIEW_HEALTH_RULESET_REPOS` is set. |

## Default reviewer models

| Role | Provider | First-pass model and effort | Delta model and effort |
| --- | --- | --- | --- |
| `codex` | `codex` | `gpt-6.2-sol` / `medium` | `gpt-6.1-terra` / `medium` |
| `claude` | `claude` | `claude-opus-5-6` / `medium` | `claude-opus-5-6` / `medium` |
| `gemini` | `agy` | `gemini-4-neon-medium` / model default | `gemini-helium-medium` / model default |

Rebased reviews use the first-pass settings. Same-head follow-ups use the delta settings.
Set the optional `_DELTA_MODEL` and `_DELTA_EFFORT` overrides in the applicable host config.
The override prefixes are `PR_REVIEW_CODEX`, `PR_REVIEW_CLAUDE`, and `PR_REVIEW_ANTIGRAVITY`.

A 10-PR offline replay compared two model tiers at two effort levels.
If weekly quota falls below 20%, revert the upgraded first-pass tier to its prior setting.
Keep fallback API spending within $25 per month.

Set `PR_REVIEW_ALERT_REPO=thelarklanlabs/pr-review` to open or update one health issue on escalations or auth failures.
Store optional unattended tokens (such as `CLAUDE_CODE_OAUTH_TOKEN`) in `~/.config/pr-review/provider.env` with mode `600`.
To fall back to OpenAI API credits when Codex hits a rate limit, add `PR_REVIEW_CODEX_FALLBACK_API_KEY=<key>` to that file.
To fall back to a Gemini API key when `agy` hits a quota or sign-in failure, add `PR_REVIEW_GEMINI_FALLBACK_API_KEY=<key>` to that file.
The retry uses the Gemini CLI (`gemini`), because `agy` cannot use an API key.
`hosts/gemini.env` sets the retry model in `PR_REVIEW_GEMINI_FALLBACK_MODEL` (`gemini-4-hydrogen`).
Use a Gemini API model name. The `agy` names with an effort suffix, such as `gemini-4-hydrogen-medium`, are not API names.

The review agents run shell commands as the bot user by default, so they can read every key in `provider.env`.
This applies to the `gh` token and to both fallback keys.
Redaction removes the fallback keys from the shell environment, but it is not a security boundary.
To isolate untrusted pull-request execution, provision the three-UID sandbox with `scripts/setup-sandbox.sh`.
Store per-role API keys in `/etc/pr-review-proxy/secrets.env` with mode `600` for `pr-review-proxy`.
Then enable `PR_REVIEW_WRAPPER_SUBMIT=1`, `PR_REVIEW_SANDBOX_USER=pr-review-sandbox`, `PR_REVIEW_PROXY_ENABLED=1`, and `PR_REVIEW_PROXY_USER=pr-review-proxy` in `~/.config/pr-review/host.env`.
Keeping per-host sandbox overrides in `~/.config/pr-review/host.env` keeps the deployment clone clean for hourly updates.
On the `gemini` host, set `PR_REVIEW_GEMINI_DRIVER=gemini` and `PR_REVIEW_GEMINI_MODEL` in `~/.config/pr-review/host.env` for proxy mode.
In sandbox mode, each run uses a disposable copy, ephemeral `HOME` and `TMPDIR`, and a stripped environment.
The sandboxed user reaches only `127.0.0.1` and `bin/pr-review-proxy`, which injects API keys outside the sandbox.
Cron requires active egress firewall rules whenever `PR_REVIEW_SANDBOX_USER` is set.
See [docs/recreate.md](docs/recreate.md) for the staged provisioning, smoke test, and cutover steps.
To limit the effect of a leaked key, restrict each fallback key to its API and give its project a budget cap.

## Private review metrics

Cron appends finding metadata to `~/.local/state/pr-review/reviews.jsonl` with mode `600`.
It records the model and effort that produced the confirmed review.
The round is one plus the number of distinct heads with earlier change requests from that reviewer.
The log includes finding paths and line numbers. It omits the review text.

Run `scripts/review-metrics.py --fetch-github --redact-private` to collect from the three reviewer hosts and query GitHub.
Use repeatable `--ssh-host` and `--input` options to select hosts and local logs.
Use `--output-dir` to change the default output path of `~/.local/state/pr-review/metrics`.
The collector creates new output directories with mode `700`. The JSON and Markdown reports have mode `600`.
Redaction aliases private names and masks PR numbers. Use `--private-repo OWNER/REPO` to supply additional private names.
Keep the reports private. They contain finding metadata even with redaction enabled.

For offline replay, pass `--input PATH --pr-data PATH`.
The PR data file is a JSON object with a `prs` array.
Each entry has `repo`, `pr`, and `state` fields. Use `MERGED` or `CLOSED` for closed PRs.
Set `private` to `true` for a private repository.
List commits in PR order, including the reviewed head.
Each commit has a `sha` and a `files` array with GitHub-style `filename` and unified `patch` fields.
Use `committed_at` timestamps with `approved_at` or `merged_at` to bound the history.
Optional `waivers` entries have `bot` and `head` fields.
A matching `quorum_events` entry with `event` set to `waived` also counts.

The report classifies findings as abandoned, waived, fixed, or unresolved.
A fix requires a later patch hunk within five lines of the finding in the same file.
The overlap is a replay heuristic. Missing commits or patches can leave findings unresolved.
Compare approval rates, duration, fallback use, and finding outcomes before changing a model tier.

## Quorum deployment

See [docs/review-quorum.md](docs/review-quorum.md) for the `services` GitHub App runbook and [docs/review-policy.md](docs/review-policy.md) for ruleset guidance.
Keep live `pr-review-quorum.env`, `repo-policy.json`, and the `.pem` key under `~/.config/pr-review/` with mode `600`.

## Test

```bash
bash scripts/verify.sh
```
