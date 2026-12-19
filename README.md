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
- `bin/pr-review-update`: Fast-forwards the repository clone from `origin/main` and runs verification.
- `bin/pr-review-health`: Reports the health of one host role. It only reads state.
- `hosts/`: Per-role environment configuration (`codex`, `claude`, `gemini`, `services`).
- `install.sh`: Prepares directories and installs the managed crontab block for a selected role.
- `github/`: The GitHub App manifest and the repository ruleset template.
- `scripts/create-app.sh`: Creates the GitHub App from the manifest and writes its private config.
- `scripts/enroll-repo.sh`: Applies merge settings, bot access, and the ruleset to one repository.
- `scripts/check-hosts.sh`: Runs `bin/pr-review-health` on each host (Proxmox SSH by default, or WSL) and lists open `[bot-health]` issues.
- `docs/recreate.md`: Rebuilds the whole system from this repository.

## Install a host role

Clone this repository into `~/projects/repos/pr-review`, run verification, and install the role schedule:

```bash
git clone https://github.com/thelarklanlabs/pr-review.git ~/projects/repos/pr-review
cd ~/projects/repos/pr-review
bash scripts/verify.sh
bash install.sh --role codex   # or claude, gemini, services
```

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
Closed and merged pull-request worktrees are removed automatically on an hourly cleanup pass.
When upgrading an older host that has ad-hoc clones directly under `~/.local/share/pr-review/work/`, remove those legacy directories manually after verifying the new layout.
All roles run `bin/pr-review-update` hourly at minute `19` (`19 * * * *`).
The updater shares the review lock and waits up to 50 minutes for a running review to finish.
It verifies each new commit in a temporary export before it moves the live clone.
A failed verification leaves the live clone and crontab unchanged.

## Check host health

`scripts/check-hosts.sh` defaults to SSH (`--transport ssh`) targeting Proxmox hosts `garage-pr-services`, `garage-pr-codex`, `garage-pr-claude`, and `garage-pr-gemini`.
Pass `--transport wsl` (or set `PR_REVIEW_HOST_TRANSPORT=wsl`) to check WSL distributions instead.

```bash
bash scripts/check-hosts.sh                                             # SSH: garage-pr-{services,codex,claude,gemini}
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
| `github` | bots | The `gh` login compared with the bot account. |
| `cli` | bots | The AI CLI version compared with the latest npm release. `agy` has no release feed. |
| `tools` | bots | Required core tools and optional reproduction tools (`pytest`, `node`, `npm`, `pwsh`) on the review `PATH`. |
| `config` | `services` | Each quorum config exists with mode `600` or `400`, and at least one exists. It does not read the file. |
| `quorum` | `services` | The exit status and age of the last poll of each App installation, from its `.status` file. |
| `ruleset` | optional | Live `main protection` ruleset drift against `github/rulesets/main.json` when `--check-ruleset` or `PR_REVIEW_HEALTH_RULESET_REPOS` is set. |

## Default reviewer models

| Role | Provider | Model | Reasoning or effort option |
| --- | --- | --- | --- |
| `codex` | `codex` | `gpt-6.1-terra` | `PR_REVIEW_CODEX_EFFORT=medium` |
| `claude` | `claude` | `sonnet` | `PR_REVIEW_CLAUDE_EFFORT=medium` |
| `gemini` | `agy` | `gemini-4-hydrogen-medium` | In the model name. `--effort` is omitted. |

Set `PR_REVIEW_ALERT_REPO=thelarklanlabs/pr-review` to open or update one health issue on escalations or auth failures.
Store optional unattended tokens (such as `CLAUDE_CODE_OAUTH_TOKEN`) in `~/.config/pr-review/provider.env` with mode `600`.
To fall back to OpenAI API credits when Codex hits a rate limit, add `PR_REVIEW_CODEX_FALLBACK_API_KEY=<key>` to that file.
To fall back to a Gemini API key when `agy` hits a quota or sign-in failure, add `PR_REVIEW_GEMINI_FALLBACK_API_KEY=<key>` to that file.
The retry uses the Gemini CLI (`gemini`), because `agy` cannot use an API key.
`hosts/gemini.env` sets the retry model in `PR_REVIEW_GEMINI_FALLBACK_MODEL` (`gemini-4-hydrogen`).
Use a Gemini API model name. The `agy` names with an effort suffix, such as `gemini-4-hydrogen-medium`, are not API names.

The review agents run shell commands as the bot user, so they can read every key in `provider.env`.
This applies to the `gh` token and to both fallback keys.
Redaction removes the fallback keys from the shell environment, but it is not a security boundary.
To limit the effect of a leaked key, restrict each fallback key to its API and give its project a budget cap.

## Quorum deployment

See [docs/review-quorum.md](docs/review-quorum.md) for the `services` GitHub App runbook and [docs/review-policy.md](docs/review-policy.md) for ruleset guidance.
Keep live `pr-review-quorum.env`, `repo-policy.json`, and the `.pem` key under `~/.config/pr-review/` with mode `600`.

## Test

```bash
bash scripts/verify.sh
```
