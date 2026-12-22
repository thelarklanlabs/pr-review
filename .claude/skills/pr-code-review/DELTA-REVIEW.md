# Delta re-review

Use this branch for a `delta-re-review` after new commits or a `same-head-followup` after new comments.

## Steps

1. Inspect only the new changes or conversation.
   - For `delta-re-review`, run `git log --oneline <prior_sha>..HEAD` and `git diff <prior_sha>..HEAD`.
     If the run context says that the base branch was merged since your prior review, do not review hunks that come from the base branch.
     If the run context reports a clean base-branch merge with empty `git show --remerge-diff`, confirm the clean merge and approve without re-auditing base changes.
     Otherwise, inspect the remerge diff for each merge commit on this pull request since `<prior_sha>`.
     When `.git` is read-only, set `GIT_OBJECT_DIRECTORY` to a scratch directory and `GIT_ALTERNATE_OBJECT_DIRECTORIES` to the repository objects directory.
     Confirm that conflict resolutions keep intended edits from both branches.
   - For `same-head-followup`, read every comment and review thread created after your prior review.
   - When the run context lists a pull-request conversation snapshot, read prior reviews and comments from that file.
   Done when you read every new hunk or comment since your prior review.
2. Verify prior concerns and shared boundaries.
   Confirm whether the code resolves every open concern from your prior review and from other reviewers.
   A concern is resolved when the fix handles the reported case.
   A rare variant of the reported case is a new finding. Classify it with the blocking bar in `SKILL.md`.
   Inspect untouched files only where the delta changes a shared contract, state format, or caller.
   Done when every open thread and affected boundary is verified.
3. Check the delta for new blocking defects.
   Work independently of the pull request description and existing CI results.
   Identify the highest-risk behavior added or changed since `<prior_sha>`.
   Check whether that behavior fails in normal use, or whether tests could pass while documented behavior still fails.
   Classify each finding with the blocking bar in `SKILL.md`.
   For a `delta-re-review`, apply the [Review rounds](SKILL.md#review-rounds) limits in `SKILL.md` when earlier change requests are 1 or more.
   Apply these limits without exception when earlier change requests are 2 or more.
   Report rare or contrived cases in the fix as non-blocking notes, even when they have a security or data-loss label.
   A required-check failure is blocking only on the files, tests, or realistic inputs of the pull request.
   A synthetic variant for syntax or features that the repository does not use is a non-blocking note.
   Done when each changed behavior that normal use reaches is verified.
