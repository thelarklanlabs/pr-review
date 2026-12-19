# First-pass review

Use this branch for a `first-pass` review or a `rebased-re-review` after a force-push.

## Steps

1. Inspect the complete diff.
   Run `git diff` with the primary diff range from the run context and read surrounding code for each changed file.
   On `rebased-re-review`, also inspect the `git range-diff` output from the run context when provided to see what changed across the rebase.
   Done when you inspect every changed hunk and each direct caller.
2. Perform a separate defect-seeking pass.
   Work independently of the pull request description and existing CI results.
   Identify the highest-risk changed behavior.
   Trace its failure paths, boundary inputs, concurrency races, and permission checks.
   Check for unintended overwrites or clobbering of existing user files or retained notes.
   Check for fail-open error handling on shell, git, or API commands.
   Check for ambient secret or credential exposure to child commands.
   Done when you verify each high-risk path against the code.
3. Audit test gaps.
   Check whether tests could pass while documented behavior still fails.
   Look for untested error branches, overly permissive mocks, or stale documentation.
   Done when every high-risk change maps to a verified check or a concrete finding.
