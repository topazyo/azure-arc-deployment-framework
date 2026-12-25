# Threat model

What an attacker could want from this project, which controls stop them, and which risks do not apply. Use it to decide whether a change needs a security control. To report a vulnerability, see [SECURITY.md](../SECURITY.md) in the repository root.

## Who is trusted

| Party | Trust | Why |
| --- | --- | --- |
| The operator who runs the module | Trusted | They already run PowerShell on the server, often elevated. The module gives them nothing they lack. |
| Files the operator names: configuration, inventory, drift baseline | Trusted as data | They are read as JSON and never run. |
| The model directory (`*.pkl`) | **Not trusted until checked** | Loading a model runs code from the file. |
| Remediation rules and actions | **Not trusted to choose a program** | A rule can only name an action that the allowlist already contains. |
| Telemetry and log text from servers | **Not trusted** | It crosses into a native command line and into output that people share. |
| Pull requests | **Not trusted** | Anyone can open one. |

## What we protect

1. **Code execution on the server.** The module often runs elevated, so a file that another user can write must never decide what runs.
2. **Credentials.** The service principal secret, tokens and workspace keys.
3. **The host's state.** Services, registry and agent settings change only when the operator asks.
4. **The repository.** It is public, so anything committed is published.

## Controls that must stay

Changing one of these needs the owner's approval and a test that fails without it.

| Control | Where |
| --- | --- |
| The model directory is checked before a model file is loaded. On Windows: owner, write access, reparse points and network paths, for the directory, its parent and each `*.pkl` file. On Linux and macOS: owner and group or world write access, and a model file must not be a symbolic link. A refusal or a missing helper stops the run. | Windows: `src/Powershell/utils/Test-ModelDirectoryTrust.ps1`, called by the scripts in `src/Powershell/AI`. Linux and macOS: `src/Python/predictive/predictor.py` |
| Arguments for the Python process are quoted by one helper. | `ConvertTo-NativeArgumentString`, used by both scripts in `src/Powershell/AI` that start the engine |
| The onboarding command is returned, never run. The secret stays a `SecureString`, and the command holds a placeholder. | `src/Powershell/core/New-ArcDeployment.ps1` |
| A remediation action runs only if the allowlist names it, with the listed arguments. `Script` and `Function` actions are refused. | `src/Powershell/remediation/Start-RemediationAction.ps1` |
| Known sensitive keys and values are redacted in logs, diagnostics and configuration output. A new output path needs the same step. | `src/Python/common/security.py`, `Get-ArcAgentConfig`, `Start-ArcDiagnostics`, `Get-AMAConfig` |
| Functions with side effects support `-WhatIf` and `-Confirm`. The wrappers in `Invoke-NetFirewallRule.ps1` do not. Nothing calls them today, and a new caller must ask first. | `src/Powershell`, as `CLAUDE.md` requires |
| Workflows have a read-only token and use actions pinned by commit. Secrets are scanned on every push. | `.github/workflows` |

On Windows the model check is in the PowerShell wrappers. Start the engine through them, not directly.

## Not a threat here

Do not add a guard, a warning or a review finding for these alone:

- **The operator passes a harmful parameter or path.** They can already run any command. The exception is the model directory, because its content becomes code.
- **The module restarts a service.** `Start-ArcRemediation` exists to do that, and it asks first unless the operator passes `-AutoApprove`.
- **Models use the pickle format.** That is a known choice. What matters is who can write to the directory.
- **Network attacks on the module.** It opens no port and runs no server.
- **Missing features.** The README lists what is not implemented. A stub that throws is a limit, not a vulnerability.

"Not a threat" means that no new guard is needed. It is not a reason to remove one that exists.

## When to stop and ask

Ask the owner first when a change would:

- load or run a file from a new place;
- turn a `SecureString` into plain text, or log a new field that could hold a secret;
- add an allowlist entry, a workflow permission, a dependency or a secret-scan exception;
- send data to a new host.
