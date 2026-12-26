---
name: verify
description: Run this repository's lint, test, analyzer and secret checks and report what passed, failed or could not run. Use after changing code and before committing, pushing or saying that work is done.
---

# Verify a change

1. Run `git add` on new files. The secret scan covers commits, staged changes and edits to tracked files, but not untracked files.
2. Run the checks from the repository root, with a 10-minute timeout:

   ```bash
   bash .claude/skills/verify/verify.sh
   ```

   While you work, run one group: `python`, `powershell` or `secrets`.

3. Act on the exit code:
   - `0`: every check that runs on Linux passed.
   - `1`: a check failed. Fix the cause and run that group again. Do not skip a test, loosen a rule or add an ignore entry.
   - `3`: a check could not run. Read `/opt/arc-cloud/status` and the matching `/opt/arc-cloud/*.log`, run `bash scripts/cloud/setup.sh` once (cloud VM only), then try again. Do not change code to fix this. If it still cannot run, report it as not run.

4. If you changed anything in `src/Powershell`, `tests/Powershell`, `install.ps1` or `uninstall.ps1`, the local result is not enough. Pester and the installer smoke test run only in CI on Windows, and a normal work branch needs a pull request to start them. Once a draft pull request is open, read the results for its last commit:

   ```bash
   gh api "repos/topazyo/azure-arc-deployment-framework/commits/$(git rev-parse HEAD)/check-runs" \
     --jq '.check_runs[] | "\(.status) \(.conclusion) \(.name)"'
   ```

   Do not run `Invoke-Pester` yourself.

5. In your report, copy the summary lines from the script and list the CI checks that are still pending. Never describe NOT RUN, NO INPUT or pending as passed. NOTE means that the checks ran on other versions than the pins: report it with the PASS. If there is a REVIEW line, say why the branch changes those files.
