# Delta re-review

Use this branch for a `delta-re-review` after new commits or a `same-head-followup` after new comments.

## Steps

1. Inspect only the new changes or conversation.
   - For `delta-re-review`, run `git log --oneline <prior_sha>..HEAD` and `git diff <prior_sha>..HEAD`.
     If the run context says that the base branch was merged since your prior review, do not review hunks that come from the base branch.
   - For `same-head-followup`, read every comment and review thread created after your prior review.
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
   Report rare or contrived cases in the fix as non-blocking notes, unless they have a security, data-loss, or required-check impact.
   A required-check impact is a failure on the files, tests, or realistic inputs of the pull request.
   A synthetic variant for syntax or features that the repository does not use is a non-blocking note.
   Done when each changed behavior that normal use reaches is verified.

## Review rounds

The run context gives the number of your earlier change requests on this pull request.
When that number is 2 or more, keep the review on the fixes and the newest changes.
In that case, block only for one of these findings:

- A prior blocking finding that is not fixed.
- A required build, test, or check failure on the repository's actual files, tests, or realistic inputs that the newest changes introduce.
- A security, data-loss, or normal-use regression that the newest changes introduce, with clear evidence.

Report all other findings as non-blocking notes.
These include rare variants of a fixed finding and new synthetic edge cases.
