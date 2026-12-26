# Azure Arc Deployment Framework

Automation framework for Azure Arc agent deployment and troubleshooting: a PowerShell module that checks prerequisites, builds the Arc onboarding command and runs diagnostics, and a Python engine that scores deployment risk from models you train.

## Features

### Core Capabilities
- Prerequisite checks (`Test-ArcPrerequisites`), including the operating system, TLS 1.2 settings, endpoint connectivity on port 443 and free disk space; the exported remediation command, `Start-ArcRemediation`, only restarts the Arc or AMA agent service
- Onboarding command generation: `New-ArcDeployment` returns the `azcmagent connect` command to run on the server. Agent installation and rollback are not implemented: the backup, install and rollback helpers that `Deploy-ArcAgent` calls are stubs that throw 'not implemented', so a deployment run fails.
- Logging (`Write-Log`) and diagnostics (`Start-ArcDiagnostics`). In diagnostics, log collection, the AMA connectivity and data collection rule checks, and the `-DetailedScan` analysis are not implemented and report `NotImplemented`.
- Configuration drift detection, run by `Start-ArcTroubleshooter` on the local machine only (optional baseline file: `-DriftBaselinePath`)

### AI/ML Features
- Predictive failure analysis using PredictiveAnalyticsEngine
- Pattern recognition via PatternAnalyzer (temporal, behavioral, failure patterns)
- Anomaly detection with ArcPredictor's `anomaly_detection` model, an IsolationForest that ArcModelTrainer trains
- TelemetryProcessor and RootCauseAnalyzer are library classes: the engine that `Get-PredictiveInsights` runs does not call them
- Remediation outcome recording with ArcRemediationLearner: the outcome passed with `--remediationoutcomejson` is counted in memory for that engine run only; the counts are not saved, so nothing is learned across runs.

## Quickstart

1. Clone the repo:
   ```bash
   git clone https://github.com/topazyo/azure-arc-deployment-framework.git
   cd azure-arc-deployment-framework
   ```

2. Set up the dev environment (creates venv, installs dependencies). It also installs a git pre-commit hook that runs pytest, PSScriptAnalyzer (Error severity, as CI does) and flake8 on every commit:
   ```powershell
   pwsh -File scripts/Initialize-DevEnvironment.ps1 -CreateVirtualEnv -InstallDependencies
   ```

3. Run tests to verify setup:
   ```bash
   python -m pytest tests/Python
   ```
   > **Caution:** run the Pester suite only on CI or on a disposable VM, and on a VM from a non-elevated session; never on your workstation or a production host. The tests dot-source framework scripts, which runs them, and load commands that change the host, such as `Start-ArcRemediation`, which can restart services; a run writes logs under `C:\ProgramData\AzureArcFramework\Logs`. CI runs the suite on a throwaway runner, redirects TEMP into a sandbox (`tests/Powershell/_support/Enable-HostMutationGuard.ps1`) and checks the host afterwards (`tests/Powershell/_support/Assert-TestHostClean.ps1`); neither makes a local run safe. The pre-commit hook from step 2 does not run this suite; a hook that an older version of the script installed still does, so run the script again to replace it.

   ```powershell
   pwsh -Command "Invoke-Pester -Path ./tests/Powershell -CI"
   ```

4. Build the onboarding command for a test server. Run these in PowerShell 7 (`pwsh`) from the repository root, after `Connect-AzAccount`, with the `Az.Accounts` and `Az.Resources` modules installed (`Initialize-ArcDeployment` needs both):
   ```powershell
   Import-Module ./src/Powershell/AzureArcFramework.psd1
   Initialize-ArcDeployment -SubscriptionId "your-subscription-id" -ResourceGroupName "your-arc-rg" -Location "eastus" -TenantId "your-tenant-id" -WhatIf
   $result = New-ArcDeployment -ServerName "TESTSERVER" -ResourceGroupName "your-arc-rg" -SubscriptionId "your-subscription-id" -Location "eastus" -TenantId "your-tenant-id"
   $result.OnboardingCommand
   ```
   With `-WhatIf`, `Initialize-ArcDeployment` does not create the resource group. `New-ArcDeployment` does not connect the server: it returns an object whose `OnboardingCommand` property is the `azcmagent connect` command to run in a PowerShell session on that server. It asks for confirmation before its last step; whether you answer Yes or No, it returns the same object, because it never runs the command.

## Prerequisites

### System Requirements
- Windows Server 2012 R2 or later
- PowerShell 5.1 or higher
- Python 3.11 or higher
- .NET Framework 4.7.2 or higher

### Azure Requirements
- Azure subscription
- Service Principal with appropriate permissions
- Azure Monitor Log Analytics workspace
- Required resource providers registered

### Network Requirements
- Outbound connectivity to Azure services
- Required endpoints accessible
- Appropriate proxy configuration (if applicable)

## Installation

### Quick Start
```powershell
# Clone the repository
git clone https://github.com/topazyo/azure-arc-deployment-framework.git

# Run installer
.\install.ps1 -InstallPath "C:\Program Files\AzureArcFramework"
```

### Manual Installation
```powershell
# Install PowerShell dependencies
# On older Windows versions the session can start without TLS 1.2, and the PowerShell Gallery needs it
if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 }
Install-Module -Name Az.Accounts -Force
Install-Module -Name Az.Resources -Force
Install-Module -Name Az.ConnectedMachine -Force
Install-Module -Name Az.Monitor -Force

# Install Python dependencies
pip install -r requirements.txt

# Import the module from the repository root
Import-Module -Name ./src/Powershell/AzureArcFramework.psd1
```

## Configuration

### Optional Environment Variables
| Variable | Required | Default | Description | Where Used |
|----------|----------|---------|-------------|------------|
| PYTHONPATH | No | N/A | Add `src` to import the `Python` package from your own code; the two command-line scripts add it themselves | Python AI components |

### Config Files
- [`src/config/ai_config.json`](src/config/ai_config.json): AI engine settings: the features and hyperparameters of each model. It does not set the model directory. `docs/Configuration.md` lists the keys that are read.
- [`src/config/server_inventory.json`](src/config/server_inventory.json): Server list for bulk ops.
- [`src/config/validation_matrix.json`](src/config/validation_matrix.json): Validation rules.

Do not commit secrets (e.g., workspace keys) to repo; use secure storage or env vars.

## Usage

### Common Commands
- **Build docs**: `pwsh -File scripts/Build-Documentation.ps1`
- **Run Python tests**: `python -m pytest tests/Python`
- **Run PowerShell tests** (CI or a disposable VM only; see the caution in Quickstart step 3): `pwsh -Command "Invoke-Pester -Path ./tests/Powershell -CI"`
- **Lint Python**: `python -m flake8 src/Python`
- **Lint PowerShell**: `pwsh -Command "Invoke-ScriptAnalyzer -Path ./src/Powershell -Recurse"`

### Typical Workflows
- **Deployment**: `Initialize-ArcDeployment` prepares the resource group, then `New-ArcDeployment` returns the onboarding command for a server (Quickstart step 4).
- **AI Insights**: Run `Get-PredictiveInsights -ServerName "SERVER01" -AIModelDirectory "C:\ArcAI\models"` (requires Python, ai_config.json and your own trained models, which are not in the repository).
- **Troubleshooting**: `Start-ArcTroubleshooter -ServerName "SERVER01"` for diagnostics.

## Project Layout
```
azure-arc-deployment-framework/
├── src/
│   ├── Powershell/        # Core cmdlets (e.g., deployment, monitoring)
│   ├── Python/           # AI/ML components (e.g., predictive analytics)
│   └── config/           # Config files (ai_config.json, etc.)
├── docs/                # Documentation (AI-Components.md, Usage.md)
├── tests/              # Test suites (Python via pytest, PowerShell via Pester)
├── scripts/           # Utilities (e.g., Initialize-DevEnvironment.ps1)
├── examples/           # Sample scripts, outdated: they call commands the module does not export
├── build/              # Build artifacts
├── Diagnostics/        # Diagnostic logs
├── .pytest_cache/      # Python test cache
└── requirements.txt    # Python deps
```

## CI/CD
GitHub Actions workflows handle linting and tests (see .github/workflows/). The pre-commit hook (added by Initialize-DevEnvironment.ps1) runs pytest, ScriptAnalyzer (Error severity) and flake8; the Pester suite runs in CI.

## Contributing
See [`CONTRIBUTING.md`](CONTRIBUTING.md "CONTRIBUTING.md") for setup, standards, and PR process.

## Security
Report security issues via [SECURITY.md](SECURITY.md). Do not commit sensitive data.

## License
This project is licensed under the MIT License - see the [`LICENSE`](LICENSE) file for details.