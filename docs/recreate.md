# Recreate the review system

Use this runbook to rebuild the review system from nothing, or to move it to a new organization.
Each step uses a file or a script in this repository.

Do not enroll a repository before it belongs to the organization.

## Which App serves which owner

Each App is private, so it can publish checks only for the account that owns it.
A ruleset must require the check from the App of the repository owner.
Otherwise the check never arrives, and every pull request is blocked.

| Repository owner | App | App ID | Config on `services` |
| --- | --- | --- | --- |
| `thelarklanlabs` (organization) | `thelarklanlabs-bot-review-quorum` | `5877283` | `~/.config/pr-review/thelarklanlabs.env` |
| `thelarklan` (user account) | `thelarklan-bot-review-quorum` | `4752010` | `~/.config/pr-review/pr-review-quorum.env` |

`scripts/enroll-repo.sh` confirms that the App is installed for an organization before it changes anything.
It cannot confirm this for a user account. For a user account, confirm it yourself, then add `--skip-install-check`.

| Part | Source in this repository |
| --- | --- |
| GitHub App definition | `github/app-manifest.json` |
| GitHub App creation and private config | `scripts/create-app.sh` |
| Repository ruleset | `github/rulesets/main.json` |
| Repository enrollment | `scripts/enroll-repo.sh` |
| Host schedules | `hosts/*.env` and `install.sh` |

## Prerequisites

1. An organization (for example `thelarklanlabs`) where `thelarklan` is an owner.
2. The bot accounts `larkbot-codex`, `larkbot-claude`, and `larkbot-gemini` as organization members.
3. Four hosts (Proxmox CTs 103–106 or WSL distributions): `services` (account `thelarklan`) and one for each bot (`codex`, `claude`, `gemini`).
4. On each host: `git`, `jq`, `curl`, `openssl`, `flock`, `shellcheck`, and `python3`.
5. On each bot host: `gh` signed in as the bot, the AI CLI signed in, and the reproduction tools (`pytest`, `node`, `npm`, `pwsh`).

## 1. Create the GitHub App

Run these steps on `services`.
The private key goes only to `services`.

1. Clone the repository and verify it:

   ```bash
   git clone https://github.com/thelarklanlabs/pr-review.git ~/projects/repos/pr-review
   cd ~/projects/repos/pr-review
   bash scripts/verify.sh
   ```

2. Write the manifest form:

   ```bash
   scripts/create-app.sh form --org thelarklanlabs --out /mnt/c/Users/CHANGE_ME/Downloads/create-app.html
   ```

3. Open the HTML file in a browser that is signed in as `thelarklan`.
4. Press the button. GitHub creates the App.
5. Copy the `code` value from the address bar of the redirect page.
6. Exchange the code within one hour:

   ```bash
   scripts/create-app.sh exchange --code CODE
   ```

   The script saves `~/.config/pr-review/<slug>.pem` with mode `600`.
   It prints the App ID and the slug. It prints no secret.
7. Open `https://github.com/apps/<slug>/installations/new`.
8. Install the App on the organization with "All repositories".
9. Get the installation ID:

   ```bash
   scripts/create-app.sh installation --org thelarklanlabs --app-id APP_ID \
     --key ~/.config/pr-review/<slug>.pem
   ```

10. Create `~/.config/pr-review/repo-policy.json` from `repo-policy.example.json` with mode `600`.
11. Write the private config for the quorum check:

    ```bash
    scripts/create-app.sh config --org thelarklanlabs --app-id APP_ID \
      --installation-id INSTALLATION_ID --key ~/.config/pr-review/<slug>.pem \
      --repository-owner-ids "$(curl -fsS https://api.github.com/orgs/thelarklanlabs | jq .id)"
    ```

12. Make sure that `QUORUM_CONFIG_FILES` in `hosts/services.env` names this file.
    `install.sh` schedules only the configs in that list that exist, and reports each one it skips.
    In a rebuild for the organization only, it skips `pr-review-quorum.env` (the user-account App).
    To keep the user-account App, restore its config and key, then run a foreground audit with that file too.
13. Run one foreground audit:

    ```bash
    QUORUM_CONFIG_FILE="$HOME/.config/pr-review/thelarklanlabs.env" QUORUM_LOG_UNCHANGED=1 \
      bin/pr-review-quorum
    ```

14. Install the schedule:

    ```bash
    bash install.sh --role services
    ```

## 2. Enroll each repository

Enroll only repositories that the organization owns.
For a repository on another account, do section 4 first.
Run this step with a `gh` login that is an owner of the organization.

Set `APP_ID` to the App ID that `create-app.sh exchange` printed in section 1.
For the App that runs now, the value is in the table above.

```bash
APP_ID=5877283   # replace with the ID from section 1 after a rebuild
scripts/enroll-repo.sh thelarklanlabs/pr-review --app-id "$APP_ID" --check verify --dry-run
scripts/enroll-repo.sh thelarklanlabs/pr-review --app-id "$APP_ID" --check verify
```

- The script stops before any change if the App is not installed on the organization for all repositories.
- It sets squash merge only, gives the three bots write access, and writes the "main protection" ruleset.
- It creates the `bot-review`, `bot-shepherd`, `shepherd-ready`, and `needs-human` labels when absent.
- It allows auto-merge only on public repositories, because GitHub Free allows it only there.
- On an existing ruleset, it keeps the CI checks and the rules and parameters that the template does not define.
  The template wins for approvals, merge methods, and bypass actors.
- GitHub Free enforces rulesets only on public repositories.
  On a private repository, the script skips the ruleset, and `bot-review-quorum` is advisory.

## 3. Install each bot host

Run these steps on `codex`, `claude`, and `gemini`.

1. Sign in to `gh` as the bot account.
2. Sign in to the AI CLI:
   - `codex`: run `codex login`.
     Optionally put `PR_REVIEW_CODEX_FALLBACK_API_KEY=<key>` in `~/.config/pr-review/provider.env` with mode `600` to retry rate-limited reviews with API credits.
   - `claude`: run `claude setup-token`.
     Put `CLAUDE_CODE_OAUTH_TOKEN=<token>` in `~/.config/pr-review/provider.env` with mode `600`.
   - `gemini`: sign in to `agy`.
     Optionally install the Gemini CLI (`@google/gemini-cli`) in `~/.local`.
     Then put `PR_REVIEW_GEMINI_FALLBACK_API_KEY=<key>` in `~/.config/pr-review/provider.env` with mode `600`.
     The cron retries an `agy` quota or sign-in failure once with that key.
     The review agent can read that file, so restrict the key to the Generative Language API.
     Set a budget on the Cloud project of the key.
3. Clone, verify, and install the role:

   ```bash
   git clone https://github.com/thelarklanlabs/pr-review.git ~/projects/repos/pr-review
   bash ~/projects/repos/pr-review/scripts/verify.sh
   bash ~/projects/repos/pr-review/install.sh --role ROLE
   ```

4. Wait for the first updater run at minute 19 of the hour.
5. Run `bash ~/projects/repos/pr-review/bin/pr-review-health --role ROLE`.
   Continue only when no line starts with `FAIL`.

## 3a. Provision the three-UID sandbox (staged cutover)

Enable the sandbox one bot host at a time.
Keep `hosts/*.env` unchanged until you provision and verify the host.

1. Preview the host changes with `--dry-run`:

   ```bash
   bash ~/projects/repos/pr-review/scripts/setup-sandbox.sh \
     --bot-user "$(id -un)" \
     --repo-dir "$HOME/projects/repos/pr-review" \
     --dry-run
   ```

2. Run the provisioning script as root:

   ```bash
   sudo bash ~/projects/repos/pr-review/scripts/setup-sandbox.sh \
     --bot-user "$(id -un)" \
     --repo-dir "$HOME/projects/repos/pr-review"
   ```

   The script creates `pr-review-sandbox` and `pr-review-proxy` as locked system accounts.
   It creates `/var/tmp/pr-review-sandbox` with setgid mode `2750` so new run folders inherit group `pr-review-sandbox`.
   It creates `/var/lib/pr-review-proxy` and `/etc/pr-review-proxy` for the proxy user.
   It installs `/usr/local/libexec/pr-review-sandbox-check` as a root-owned verifier.
   It installs `/etc/sudoers.d/pr-review-sandbox` with mode `0440` after `visudo` validation.
   It loads atomic `nftables` rules that restrict `pr-review-sandbox` to `127.0.0.1` and `::1`.

3. Create `/etc/pr-review-proxy/secrets.env` with the API key for that host role:
   - `codex`: set `CODEX_API_KEY=<key>`.
   - `claude`: set `ANTHROPIC_API_KEY=<key>`.
   - `gemini`: set `GEMINI_API_KEY=<key>`.

   Set ownership and mode `0600` for the proxy user:

   ```bash
   sudo chown pr-review-proxy:pr-review-proxy /etc/pr-review-proxy/secrets.env
   sudo chmod 0600 /etc/pr-review-proxy/secrets.env
   ```

4. Confirm `pr-review-sandbox` and `pr-review-proxy` can traverse the repository path and provider CLI path.
   On hosts with a `0700` home directory, install the provider CLI under `/usr/local/bin` or grant traversal on parent folders.
   Then verify provisioning and run the live three-UID smoke test as the bot user:

   ```bash
   sudo -n /usr/local/libexec/pr-review-sandbox-check
   bash ~/projects/repos/pr-review/scripts/smoke-sandbox-3uid.sh --provider-bin "$(command -v CLI)"
   ```

   Replace `CLI` with `codex`, `claude`, or `gemini`.
   If the current shell has not refreshed its supplementary groups yet, open a new login session or run via `sg pr-review-sandbox`.
   Continue only when every line starts with `OK`.

5. Enable wrapper submission, the sandbox user, and the loopback proxy in `~/.config/pr-review/host.env` with mode `600`:

   ```bash
   mkdir -p ~/.config/pr-review
   cat > ~/.config/pr-review/host.env <<'EOF'
   PR_REVIEW_WRAPPER_SUBMIT=1
   PR_REVIEW_SANDBOX_USER=pr-review-sandbox
   PR_REVIEW_PROXY_ENABLED=1
   PR_REVIEW_PROXY_USER=pr-review-proxy
   EOF
   chmod 600 ~/.config/pr-review/host.env
   ```

   Keep these per-host overrides outside the repository clone so `bin/pr-review-update` continues hourly updates.
   When `PR_REVIEW_SANDBOX_USER` is set, `PR_REVIEW_EGRESS_REQUIRED` defaults to `1` so cron fails closed without active firewall rules.
   On the `gemini` host, also add `PR_REVIEW_GEMINI_DRIVER=gemini` and `PR_REVIEW_GEMINI_MODEL=<api-model>` to `~/.config/pr-review/host.env`.
   The `agy` driver uses OAuth and cannot use the API-key proxy.

6. Install the updated crontab and verify host health:

   ```bash
   bash ~/projects/repos/pr-review/install.sh --role ROLE
   bash ~/projects/repos/pr-review/bin/pr-review-health --role ROLE
   ```

   Confirm that `clone`, `crontab`, and `sandbox` report `OK`.

## 4. Move a repository into the organization

Do these steps without a pause.
After the transfer, the old ruleset still requires the check from the user-account App.
That App cannot publish in the organization, so pull requests stay blocked until step 3.

1. Make sure that `services` runs the organization App: `crontab -l` shows a line for `thelarklanlabs.env`.
2. Transfer the repository on GitHub.
3. Enroll it with the organization App (section 2). Use `--dry-run` first.
4. Confirm the check: on an open pull request, `bot-review-quorum` comes from `thelarklanlabs-bot-review-quorum`.

## 5. Move this repository to a new owner

Do section 4 for this repository first. Then:

1. On each host, point the clone at the new URL and install the role again:

   ```bash
   cd ~/projects/repos/pr-review
   git remote set-url origin https://github.com/NEW_OWNER/pr-review.git
   bash install.sh --role ROLE
   ```

   `install.sh` reads the updater URL from the `origin` remote.
2. Update `PR_REVIEW_OWNER` and `PR_REVIEW_ALERT_REPO` in `hosts/*.env` with a pull request.

## 6. Export the live configuration

Compare the live rulesets with `github/rulesets/main.json`:

```bash
for repo in $(gh repo list thelarklanlabs --json nameWithOwner --jq '.[].nameWithOwner'); do
  gh api "repos/$repo/rulesets" --jq '.[] | "\(.id) \(.name)"' | sed "s|^|$repo |"
done
```

Use `scripts/enroll-repo.sh --dry-run` to see the ruleset that the script writes.
