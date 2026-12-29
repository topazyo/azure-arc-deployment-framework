# Usage Guide

This guide provides instructions on how to use the Azure Arc Framework PowerShell modules, focusing on core functionalities and AI-enhanced operations.

## General Usage Notes

### Installation and Import
Import the module by the path of its manifest. From the repository root:
```powershell
Import-Module .\src\Powershell\AzureArcFramework.psd1
```

### Prerequisites
*   **PowerShell Version**: 5.1 or higher.
*   **Azure Az PowerShell Modules**: Several cmdlets require `Az.Accounts` and `Az.Resources`. Others might require additional Az modules (e.g., `Az.ConnectedMachine` for agent operations not directly covered by these specific cmdlets). Install them via `Install-Module -Name Az -Scope CurrentUser -Repository PSGallery -Force`. On older Windows versions, first run the TLS 1.2 line from the Manual Installation section of `docs/Installation.md` in the same session.
*   **Azure Login**: For cmdlets interacting with Azure (like `Initialize-ArcDeployment`), ensure you are logged into Azure using `Connect-AzAccount` with appropriate permissions.
*   **Python for AI Features**: For `Get-PredictiveInsights`, Python (3.x recommended) must be installed and accessible. The `invoke_ai_engine.py` script (part of this framework) must also be present.

### Configuration File (`src/config/ai_config.json`)
Advanced configuration for the Python AI engine (e.g., thresholds, feature lists for analysis, model parameters for training) is managed in `src/config/ai_config.json`. For details on customizing AI behavior or retraining models, refer to the `AI-Components.md` document or specific configuration guides.

### Model Training
Predictive models are trained using Python scripts (e.g., `ArcModelTrainer` detailed in `AI-Components.md`). This is a separate process from the PowerShell cmdlet usage. The cmdlets consume the outputs of these trained models via the AI engine.

## Core Framework Cmdlets

### 1. Preparing Azure Environment: `Initialize-ArcDeployment`
*   **Purpose**: Prepares your Azure environment for onboarding Azure Arc-enabled servers. It ensures the specified subscription is active and creates or validates the target resource group where Arc server resources will reside.
*   **Syntax Example**:
    ```powershell
    Initialize-ArcDeployment -SubscriptionId "your-subscription-id" -ResourceGroupName "your-arc-rg" -Location "eastus" -Tags @{Project="ArcProject"; CostCenter="123"} [-TenantId "your-tenant-id"] [-WhatIf]
    ```
*   **Key Parameters**:
    *   `-SubscriptionId`: (Required) The ID of the Azure subscription to use.
    *   `-ResourceGroupName`: (Required) The name of the resource group for Arc-enabled servers.
    *   `-Location`: (Required) The Azure region for the resource group (e.g., "eastus", "westeurope").
    *   `-Tags`: (Optional) A hashtable of tags to apply to the resource group.
    *   `-TenantId`: (Optional) The Azure Active Directory tenant ID. If not provided, the default tenant for the logged-in account is used.
*   **Output**: Returns a PSCustomObject with details of the configured (or created) resource group, including its name, location, provisioning state, and tags.
*   **Prerequisites**:
    *   User must be logged into Azure (`Connect-AzAccount`) with permissions to read subscriptions and resource groups, and potentially create/update resource groups.
    *   Azure Az PowerShell modules `Az.Accounts` and `Az.Resources` must be installed.
*   **Note**: This cmdlet supports `-WhatIf` and `-Confirm` to preview changes before they are made.

### 2. Onboarding Servers to Azure Arc: `New-ArcDeployment`
*   **Purpose**: Generates the `azcmagent connect` command required to onboard the server where the command will be executed to Azure Arc. This function helps ensure all necessary parameters are correctly formatted for the Azure Connected Machine agent.
*   **Syntax Example**:
    ```powershell
    # Basic onboarding command generation
    $onboardingCommand = New-ArcDeployment -ServerName "MyWebServer01" -ResourceGroupName "your-arc-rg" -SubscriptionId "your-subscription-id" -Location "eastus" -TenantId "your-tenant-id"
    Write-Host "Run this command on MyWebServer01:"
    Write-Host $onboardingCommand.OnboardingCommand

    # With optional parameters like tags, correlation ID, and Service Principal.
    # The returned OnboardingCommand carries the <SERVICE_PRINCIPAL_SECRET> placeholder, never the secret.
    $securePassword = Read-Host -AsSecureString "Enter SPN Secret"
    New-ArcDeployment -ServerName "MyFileServer02" -ResourceGroupName "your-arc-rg" -SubscriptionId "your-subscription-id" -Location "westeurope" -TenantId "your-tenant-id" `
        -Tags @{OS="Windows"; Role="FileServer"} `
        -CorrelationId (New-Guid).Guid `
        -ServicePrincipalAppId "your-spn-app-id" -ServicePrincipalSecret $securePassword
    ```
*   **Key Parameters**:
    *   `-ServerName`: (Required) Informational name for the server being onboarded. Used in logging.
    *   `-ResourceGroupName`, `-SubscriptionId`, `-Location`, `-TenantId`: (Required) Azure target details for the Arc server resource.
    *   `-Tags`: (Optional) Hashtable of tags for the Azure Arc server resource.
    *   `-CorrelationId`: (Optional) A GUID for tracking the onboarding operation.
    *   `-Cloud`: (Optional) Specifies the Azure cloud (e.g., "AzureCloud", "AzureUSGovernment"). Defaults to "AzureCloud".
    *   `-ProxyUrl`, `-ProxyBypass`: (Optional) For configuring agent proxy settings.
    *   `-ServicePrincipalAppId`, `-ServicePrincipalSecret`: (Optional) For onboarding using a Service Principal. The secret should be a `SecureString`. It is only checked for presence and is not placed in the generated command.
    *   `-AgentInstallationScriptPath`, `-AgentInstallationArguments`: (Optional) Path to a custom agent installation script and its arguments. Note: The current version only provides a placeholder for executing this script.
*   **Output**: Returns a PSCustomObject containing the fully constructed `azcmagent connect` command (`OnboardingCommand`) and other details like `ServerName`, `ResourceGroupName`, etc. When `-ServicePrincipalAppId` and `-ServicePrincipalSecret` are supplied, the command carries the literal placeholder `<SERVICE_PRINCIPAL_SECRET>` in place of the secret. The secret is never converted to plain text or written to output.
*   **Action Required**: The primary output is the `OnboardingCommand`. **The user must copy this command and execute it in a PowerShell session with appropriate permissions on the target server to complete the Azure Arc onboarding process.** If the command contains `<SERVICE_PRINCIPAL_SECRET>`, replace the placeholder with the service principal secret on the target server when executing it, and do not save the edited command.
*   **Agent Installation**: The Azure Connected Machine agent must be installed on the target server *before* running the `azcmagent connect` command. This function can conceptually trigger a custom installation script if `-AgentInstallationScriptPath` is provided, but the execution is currently a placeholder.
*   **Note**: This cmdlet supports `-WhatIf` and `-Confirm` for the conceptual execution of the agent installation script and the onboarding command (though direct execution of `azcmagent connect` is not performed by this script in the current version).

### 3. Troubleshooting Arc-enabled Servers: `Start-ArcTroubleshooter`
*   **Purpose**: Runs a troubleshooting session for one server. It collects the system state and the Arc diagnostics, checks configuration drift, analyzes the results, hands the analysis to remediation only when `-AutoRemediate` is given, and ends with a deployment-health check.
*   **Syntax Example**:
    ```powershell
    # Basic troubleshooting session; the transcript and report go to .\Logs
    Start-ArcTroubleshooter -ServerName "ProblematicServer01"

    # Add the Azure Monitor Agent (AMA) diagnostics for a workspace and collect more detail
    Start-ArcTroubleshooter -ServerName "ProblematicServer01" -WorkspaceId "your-workspace-id" -DetailedAnalysis -OutputPath "C:\ArcLogs"
    ```
*   **Key Parameters**:
    *   `-ServerName`: (Required) The server to troubleshoot.
    *   `-WorkspaceId`: (Optional) Log Analytics workspace ID. It is passed to the diagnostics collection, and the AMA section that collection returns is added to the session when it is not empty.
    *   `-DetailedAnalysis`: (Optional) Requests deeper diagnostics collection where supported.
    *   `-AutoRemediate`: (Optional) Hands the analysis to `Start-ArcRemediation` (see the known issue below).
    *   `-OutputPath`: (Optional) Directory for the transcript and the JSON report. Defaults to `./Logs`.
    *   `-DriftBaselinePath`: (Optional) Drift baseline JSON for the configuration-drift step (see "Running drift checks with a custom baseline" below).
*   **Output**: Returns the session as an object. `Status` is `Completed`, or `Failed` when a step throws, in which case `Error.Message` holds the message. `Completed` means the session ran to its end, not that the server is healthy: read `FinalState`, the deployment-health result. `Components` holds one entry per step before the analysis, and `Analysis` the findings.
*   **Files**: The session writes a transcript (`ArcTroubleshooting_<timestamp>.log`) and a JSON report (`TroubleshootingReport_<timestamp>.json`) under `-OutputPath`, also when it ends `Failed`. The diagnostics step writes `ArcDiagnostics_<server>_<timestamp>.json` under `.\Diagnostics` in the current directory, not under `-OutputPath`; in `<server>`, each character other than an ASCII letter, digit, dot or hyphen becomes `_`.
*   **Note**: With `-WhatIf`, the collection and analysis steps still run, but no transcript, report or diagnostics file is written.
*   **Known issue**: In this release `-AutoRemediate` repairs nothing. The session hands its whole analysis to `Start-ArcRemediation`, which finds no component to act on, so the one result in `Remediation` lists a single `NotImplemented` action.

## AI-Enhanced Operations

### 1. Getting Predictive Insights: `Get-PredictiveInsights`
*   **Purpose**: Retrieves AI-driven predictive insights for a specified server. These insights can include risk assessments, health status predictions, potential failure predictions, and actionable recommendations.
*   **Syntax Example**:
    ```powershell
    # Get full insights for a server
    $insights = Get-PredictiveInsights -ServerName "MyCriticalServer01"
    $insights | Format-List * # Display all properties

    # Get specific health-focused insights
    Get-PredictiveInsights -ServerName "MyWebServer02" -AnalysisType "Health"

    # Using a specific Python executable and script path (if not found automatically)
    Get-PredictiveInsights -ServerName "DevServer03" -PythonExecutable "C:\Python39\python.exe" -ScriptPath "C:\Projects\AzureArcFramework\src\Python\invoke_ai_engine.py"
    ```
*   **Key Parameters**:
    *   `-ServerName`: (Required) The name of the server for which to retrieve insights.
    *   `-AnalysisType`: (Optional) Type of analysis to perform. Options: "Full", "Health", "Failure", "Anomaly". Defaults to "Full".
    *   `-PythonExecutable`: (Optional) Path to the Python executable (e.g., `python.exe`, `python3`). If not provided, the script attempts to find `python` or `python3` in the system PATH.
    *   `-ScriptPath`: (Optional) Full path to the `invoke_ai_engine.py` script. If not provided, the script attempts to find it relative to its own location.
*   **Output**: Returns a PowerShell custom object converted from the JSON output generated by the Python AI engine. The object structure typically includes:
    *   `overall_risk`: Contains `score`, `level`, `confidence`, `contributing_factors` and `analysis_scope`, computed only from the models the analysis type runs: `Full` runs the health, failure and anomaly models, and `Health`, `Failure` and `Anomaly` each run only that model. `analysis_scope` lists the models that ran. `score` is the weighted risk of those models (weights 0.4 health, 0.4 failure, 0.2 anomaly) divided by the sum of their weights, so for a single-model type it is that model's risk; the anomaly model's risk is 1 when it flags an anomaly and 0 otherwise, so an `Anomaly` score is 0.0 or 1.0. `confidence` is model certainty from 0.0 to 1.0, not a calibrated probability: the mean of abs(2p - 1) over the health model's healthy probability and the failure model's failure probability, for those of the two that ran, so a probability of 0.5 counts as certainty 0.0; it is null when only the anomaly model ran. The anomaly score does not enter it.
    *   `health_status`: Predicted health status and probability; null when the analysis type does not run the health model.
    *   `failure_risk`: Predicted failure probability and specific predicted failures; null when the analysis type does not run the failure model.
    *   `anomalies`: Information about detected anomalies and scores; null when the analysis type does not run the anomaly model.
    *   `patterns`: Identified operational patterns.
    *   `recommendations`: A list of actionable recommendations with priority and details.
    *   `input_servername`, `input_analysistype`: The server name and analysis type the engine received. There is no top-level `timestamp`.
    *   `PSServerName`, `PSAnalysisType`: Parameters passed from PowerShell, added for cross-reference.
*   **Current AI Engine State**: **Important Note:** The underlying Python AI engine (`invoke_ai_engine.py`) currently uses a **placeholder engine**. This means the insights returned are for demonstration and testing the PowerShell-Python pipeline. They are generated based on simple logic (e.g., server name length) and are **not based on actual trained Machine Learning models or deep telemetry analysis yet.**
*   **Prerequisites**:
    *   Python 3.x must be installed and accessible via the system PATH or the `-PythonExecutable` parameter.
    *   The `invoke_ai_engine.py` script must be present at its default relative location (`../../src/Python/`) or the path specified via `-ScriptPath`.

### 2. AI Remediation Workflow: `Start-AIRemediationWorkflow`
*   **Purpose**: Runs the pattern-to-remediation pipeline on the local computer: finds issues in the input, looks up remediation actions for them, runs the actions, checks their results, and returns a summary object.
*   **Common syntax**:
    ```powershell
    $diagnostics = Get-Content 'tests/Powershell/fixtures/diagnostics_pattern_sample.json' -Raw | ConvertFrom-Json
    Start-AIRemediationWorkflow -InputData $diagnostics -RemediationMode Assisted `
      -IssuePatternDefinitionsPath 'tests/Powershell/fixtures/issue_patterns_sample.json' `
      -RemediationRulesPath 'tests/Powershell/fixtures/remediation_rules_sample.json' `
      -ValidationRulesPath 'tests/Powershell/fixtures/validation_rules_sample.json' `
      -LogPath '.\Logs\remediation.log'
    ```
*   **Key parameters**:
    *   `-InputData`: (Required) One or more objects, such as the output of `ConvertFrom-Json`. Convert a hashtable with `[pscustomobject]` first, because patterns do not match hashtable keys. A file path is not read: the run ends with `OverallStatus` `FailedWithError`.
    *   `-IssuePatternDefinitionsPath`: JSON file with an `issuePatterns` list; the built-in patterns are used if omitted. Operators: `Equals`, `NotEquals`, `Contains`, `StartsWith`, `EndsWith`, `GreaterThan`, `GreaterThanOrEqual`, `LessThan`, `LessThanOrEqual` and `MatchesRegex`.
    *   `-RemediationRulesPath`: JSON file with a `remediationRules` list; the built-in rules are used if omitted. A rule applies when its `AppliesToId` or `RemediationActionId` equals the pattern's `SuggestedRemediationId`, or the pattern's `IssueId` when it has no suggested ID. Only the first rule that applies is used.
    *   `-RecommendationRulesPath`: JSON file with a `rules` list; the built-in rules are used if omitted. When a rule's `IfCondition` matches the features of an input item, the entries in its `ThenRecommend` list are added to the actions, at most three per input item.
    *   `-ValidationRulesPath`: JSON file with a `validationRules` list, matched to actions by `AppliesToRemediationActionId`; the steps are derived from the action if omitted. With `MergeBehavior` `Replace` (the default) only the rule's steps are used; `AppendDerived` adds the steps derived from the action. An action without a matching rule gets the derived steps.
    *   `-RemediationMode`: `Assisted` or `Automatic`. `Assisted` (the default) asks before each action and runs it only if you answer `y`; `Automatic` does not ask. In a PowerShell session started with `-NonInteractive`, the first `Assisted` prompt ends the run with `FailedWithError`. With `-WhatIf`, no action runs and no log file is written.
    *   `-FindIssuePatternsPath` / `-GetRemediationActionPath`: Load that stage from another `.ps1` file, which must hold only the stage's function; any other file is not loaded. The defaults are the module's own scripts, whatever the current directory is. The workflow runs the file you name, so pass only one you trust. Without `Find-IssuePatterns` the run finds no patterns and does not stop. Without `Get-RemediationAction` the rule file is checked but not used, and the pattern's `SuggestedRemediationId` (or `REM_` plus its `IssueId`) is reported as a manual action.
*   **Actions**: The workflow does not back anything up before it runs an action. `Manual` actions are not executed; they are reported as `ManualActionRequired`. `Script` and `Function` actions are refused, and so is an `Executable` action that is not listed in `src/Powershell/remediation/actions/allowlist.json`. A listed action runs only the file and arguments given there.
*   **Outputs**: A summary object with `OverallStatus`, the counts `PatternsDetected`, `ActionsResolved` and `ActionsExecuted`, and the details in `RemediationsAttempted`, `RemediationResults` and `ValidationReports`. `ActionsExecuted` also counts manual and refused actions and, in `Automatic` mode, actions that `-WhatIf` skipped, so `Completed` can mean that only manual actions were reported. It is also the status when every action was skipped; `RemediationsAttempted` shows `SkippedByUser` or `SkippedWhatIf`.
*   **Error handling**: Each file you name with `-IssuePatternDefinitionsPath`, `-RecommendationRulesPath`, `-RemediationRulesPath` or `-ValidationRulesPath` is checked before any stage runs. The path must match one readable file that holds one valid JSON object with entries in its list, and its text must start with `{` (blanks may come first, a comment may not). If a file fails the check, the run writes a warning that names the parameter, runs no action and ends with `FailedWithError`. A blank path counts as omitted. An error that stops the run is logged, not thrown, and sets `OverallStatus` to `FailedWithError`. A refused action sets it to `CompletedWithFailures`.

### 3. Validation rules and drift baselines (samples)
- Sample validation rules JSON: tests/Powershell/fixtures/validation_rules_sample.json (per-action steps, merge behaviors Replace/AppendDerived).
- Sample drift baseline JSON: tests/Powershell/fixtures/drift_baseline.json (registry, service, firewall, and audit expectations).
- See docs/Validation-Fixtures.md for structure and authoring guidance.

#### Running drift checks with a custom baseline
The drift check is a step of `Start-ArcTroubleshooter`. It compares the local computer with the baseline, so run it on the server that you want to check. Built-in checks replace each section that the file does not provide, or all of them when the file is missing or unreadable. For any server name other than the computer name, `localhost` or `.`, the step reports `NotSupported`. The returned session and the JSON report hold the result in the `ConfigurationDrift` entry of `Components`.

```powershell
Start-ArcTroubleshooter -ServerName $env:COMPUTERNAME -DriftBaselinePath 'C:\baselines\arc-drift.json' -OutputPath '.\Logs'
```

#### Supplying validation rules to AI remediation
```powershell
# Run AI remediation workflow with validation rules
Start-AIRemediationWorkflow -InputData $diagnostics -RemediationMode 'Assisted' `
    -ValidationRulesPath 'C:\baselines\validation_rules.json' `
    -LogPath 'C:\Logs\remediation.log'
```

## Best Practices

### 1. Deployment
- Always run prerequisite checks
- Use staging environments
- Implement proper error handling
- Maintain deployment logs
- Validate post-deployment

### 2. Monitoring
- Regular health checks
- Monitor resource usage
- Track performance metrics
- Review logs regularly

### 3. Maintenance
- Regular updates
- Configuration backups
- Document changes
- Test in staging
- Maintain audit logs

## Troubleshooting Guide

### 1. Common Issues
- Connectivity problems
- Authentication failures
- Resource constraints
- Configuration drift
- Performance issues

### 2. Diagnostic Tools
```powershell
# Run diagnostics
Start-ArcDiagnostics -ServerName "SERVER01"
```
