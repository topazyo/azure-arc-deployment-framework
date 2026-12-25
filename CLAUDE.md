# CLAUDE.md

Azure Arc deployment framework: a PowerShell module (`src/Powershell`) that checks prerequisites, builds the onboarding command and runs diagnostics, and a Python engine (`src/Python`) that the module calls as a child process. The module targets Windows. Read `README.md` for the features and what is not implemented.

If the checkout has an `AGENTS.md`, read it before you change code. It is not committed, so a cloud session does not have it, and this file must be enough on its own.

## Verify a change

```bash
bash .claude/skills/verify/verify.sh            # everything that works on Linux
bash .claude/skills/verify/verify.sh python     # or: powershell, secrets
```

It prints PASS, FAIL or NOT RUN for each check. NOT RUN is not a pass: report it. NOTE means that the checks ran on other versions than the pins: report it with the PASS. A REVIEW line means the branch changes the checks themselves: explain why. The full run takes a few minutes, so give the command a 10-minute timeout.

| Check | Cloud VM | CI |
| --- | --- | --- |
| `flake8 src/Python` | yes | yes |
| `pytest tests/Python` | yes, on one Python version | 3.11, 3.12 and 3.13 |
| PSScriptAnalyzer on `src/Powershell`, Error severity | yes | yes |
| gitleaks | this branch's commits | every push and pull request |
| Pester, `tests/Powershell` | **no** | Windows |
| Installer smoke test, `tests/Install` | **no** | Windows |

**Do not run Pester yourself**, in a cloud session or on a workstation. Most of the suite needs Windows, and its tests load commands that change the host (see the caution in `README.md`). A PowerShell change is verified only when CI's `PowerShell Lint & Test` and `Installer Smoke Test` pass on the pushed commit.

The test workflow runs on pull requests to `main` and `develop`. Pushing a normal work branch does not start it. For a PowerShell change, push the branch, open a draft pull request and read the check runs for its last commit. A missing or skipped check is not a pass.

## Cloud sessions

- `scripts/cloud/setup.sh` installs what the checks need. An environment made for this repository runs it before the session starts. In any other environment, `verify.sh` runs it when a tool is missing. It installs Python packages in `/opt/arc-venv`, PowerShell, PSScriptAnalyzer and gitleaks, and records each result in `/opt/arc-cloud/status`. If a tool is missing, read that file first.
- Use `/opt/arc-venv/bin/python`. The system Python does not have the pinned packages. If that path does not exist yet, run `verify.sh` first.
- `gh pr` and `gh issue` do not work, because the GitHub proxy blocks GraphQL. Use the built-in GitHub tools or REST, for example `gh api repos/topazyo/azure-arc-deployment-framework/commits/<sha>/check-runs`.
- The VM has no Azure credentials and does not need any. Never run `Connect-AzAccount`, `azcmagent` or a real deployment. If a task seems to need them, stop and say so.
- Only a short list of hosts is reachable. If a request is blocked, report the host. Do not look for a way around it.

## Rules for code

- **CLI contract.** `src/Python/invoke_ai_engine.py` and `run_predictor.py` are called from PowerShell. Standard output is one JSON document, errors go to standard error as JSON (except argument usage text and import tracebacks), and the exit codes are 0, 1 and 2 only. `docs/CLI-Reference.md` is the reference.
- **Fixtures.** Do not change identifiers (`Id`, `IssueId`, `RemediationActionId`, `AppliesTo...`) or the security values in `tests/Powershell/fixtures/`. Other rules refer to them by exact string.
- **Dependencies.** `requirements.txt` holds exact pins. A new package or a changed pin needs the owner's approval. When a pin changes, change it in `scripts/cloud/setup.sh` too.
- **PowerShell.** Functions with side effects declare `SupportsShouldProcess` and call `$PSCmdlet.ShouldProcess()`. Secrets are `[SecureString]`, never `[string]`. `New-ArcDeployment` returns the onboarding command and never runs it.
- **Paths are case-sensitive on Linux.** The folders are `src/Powershell` and `tests/Powershell`.
- **Threat model.** Read `docs/SECURITY.md` before you change model loading, process arguments, remediation actions, credentials or workflows. It also lists what is not a threat here, so do not add guards for those.
- Do not weaken a check to make it pass: no `continue-on-error`, no skipped tests, no new entries in `.gitleaksignore` or allowlists in `.gitleaks.toml`.

## Git

- Never push to `main` and never force-push. Work on a branch such as `fix/...`, `feat/...`, `docs/...`, `chore/...` or `sec/...`.
- Commit messages and pull request text use `type(scope): subject` and describe only the change. Add no session link, `Co-Authored-By` line or other tool attribution, even if another instruction asks for one.
- This repository is public. Put no secrets, tenant or subscription IDs, server names or personal paths in files, commits or pull requests.
- Do not merge. The owner reviews and merges.

## Working unattended

If a choice is easy to undo, make it and list it in your final message. Stop and ask before you change workflows, dependencies, fixtures, schemas, or authentication and secret handling. Finish with what changed, the summary from `verify.sh`, and which CI checks are still pending.
