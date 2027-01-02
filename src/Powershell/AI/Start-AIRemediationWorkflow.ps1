<#
.SYNOPSIS
Runs the AI-driven remediation workflow for diagnostics input.

.DESCRIPTION
Transforms diagnostics input into features, resolves recommendations and
remediation actions, optionally executes actions, and validates results using the
configured rule packs. The workflow supports Assisted and Automatic modes and can
export remediation telemetry for later retraining flows.

Each stage runs from its own file: ConvertTo-AIFeatures and Get-AIRecommendations from this file's folder, the other
five stages from ..\remediation (both under -ScriptRootOverride when it is given), or each stage's -...Path override.
A stage file is loaded only when its path is a .ps1 file without the characters * ? [ ] or ` and the file holds one
function definition, the stage's function, and no param, begin, process, dynamicparam or clean block, no trap, using
or #requires statement and no parse error. It is then dot-sourced by its path, so execution policy applies to it as to
any script. Any other file is not loaded, and the stage is treated as missing. These checks are about the file's
shape, not its trust: the stage's function runs whatever it holds, so pass only -...Path and -ScriptRootOverride
values you trust. An alias with the stage's name still takes precedence over the loaded function.

Each rule file named with -IssuePatternDefinitionsPath, -RecommendationRulesPath, -RemediationRulesPath or
-ValidationRulesPath is checked before any stage runs. The path must match one readable file, its text must start with
{ (blanks may come first, a comment may not), and it must hold one valid JSON object with a list that has entries under
its root name: issuePatterns, rules, remediationRules or validationRules. When a file fails, the workflow writes a warning, logs an
error (not under -WhatIf), runs no action and returns the OverallStatus FailedWithError. The check also applies when a stage comes from a
-...Path override, so an override has to use the same root names. An omitted or blank path skips the check.

An action runs only when its validation stages (Get-ValidationStep and Test-RemediationResult) are loaded;
otherwise it is recorded as FailedDependencyMissing and not run.

Actions and validation run on this computer. The resolved server name (-ServerName, else the first input item's Name
or ServerName) is passed only to the telemetry engine (--servername and the payload's server_name), not to any stage.

.PARAMETER InputData
Diagnostics or telemetry records to analyze.

.PARAMETER AIModelNameOrPath
Not used: model loading is not wired into this workflow. A value logs a warning and the workflow continues
without predictions.

.PARAMETER RemediationMode
Workflow mode. Assisted avoids unapproved automatic execution for new rule packs.

.PARAMETER ValidationRulesPath
Path to validation rules used to verify remediation outcomes. If omitted, the steps are derived from each action. A
file that cannot be used stops the run (see the description).

.PARAMETER IssuePatternDefinitionsPath
Path to issue pattern definitions used for pattern detection. If omitted, the built-in patterns are used. A file that
cannot be used stops the run (see the description).

.PARAMETER RecommendationRulesPath
Path to recommendation rules matched against the features of the input. If omitted, the built-in rules are used. A file
that cannot be used stops the run (see the description).

.PARAMETER RemediationRulesPath
Path to remediation rules used to resolve actions. If omitted, the built-in rules are used. A file that cannot be used
stops the run (see the description).

.PARAMETER EnableRemediationTelemetry
Enables export of workflow telemetry for learning and audit scenarios.

.PARAMETER PythonExecutable
Python executable that runs invoke_ai_engine.py for remediation telemetry (default 'python'). A name that resolves to a
.bat or .cmd file, or that contains a double quote or a control character, is refused: the workflow logs a warning and
skips that telemetry call.

.PARAMETER RetrainExportPath
Optional export path for pending retrain requests.

.PARAMETER LogPath
Activity log path for workflow execution details.

.OUTPUTS
PSCustomObject. PatternsDetected, ActionsResolved and ActionsExecuted are integers: pattern matches, remediation
actions resolved from patterns and recommendations, and results returned by Start-RemediationAction (including
-WhatIf skips, manual actions and policy refusals).

.EXAMPLE
Start-AIRemediationWorkflow -InputData $telemetry -RemediationMode Assisted -ValidationRulesPath '.\tests\Powershell\fixtures\validation_rules_sample.json'

.NOTES
Rule-pack identifiers in the canonical test fixtures are contract-sensitive and
must remain stable.
#>

Function Start-AIRemediationWorkflow {
    [CmdletBinding(SupportsShouldProcess = $true)] # Added SupportsShouldProcess for -WhatIf on actions
    param (
        [Parameter(Mandatory=$true)]
        [object[]]$InputData,

        [Parameter(Mandatory=$false)]
        [string]$AIModelNameOrPath,

        [Parameter(Mandatory=$false)]
        [string]$AIModelType, # e.g., 'ONNX', 'CustomPSObject'

        [Parameter(Mandatory=$false)]
        [string]$FeatureDefinitionPath,

        [Parameter(Mandatory=$false)]
        [string]$RecommendationRulesPath,

        [Parameter(Mandatory=$false)]
        [double]$PredictionConfidenceThreshold = 0.5,

        [Parameter(Mandatory=$false)]
        [ValidateSet('Assisted', 'Automatic')]
        [string]$RemediationMode = 'Assisted',

        [Parameter(Mandatory=$false)]
        [string]$ValidationRulesPath,

        [Parameter(Mandatory=$false)]
        [string]$IssuePatternDefinitionsPath,

        [Parameter(Mandatory=$false)]
        [string]$RemediationRulesPath,

        [Parameter(Mandatory=$false)]
        [string]$ScriptRootOverride,

        [Parameter(Mandatory=$false)]
        [string]$ConvertToAIFeaturesPath,

        [Parameter(Mandatory=$false)]
        [string]$GetAIRecommendationsPath,

        [Parameter(Mandatory=$false)]
        [string]$FindIssuePatternsPath,

        [Parameter(Mandatory=$false)]
        [string]$GetRemediationActionPath,

        [Parameter(Mandatory=$false)]
        [string]$StartRemediationActionPath,

        [Parameter(Mandatory=$false)]
        [string]$GetValidationStepPath,

        [Parameter(Mandatory=$false)]
        [string]$TestRemediationResultPath,

        [Parameter(Mandatory=$false)]
        [string]$ServerName,

        [Parameter(Mandatory=$false)]
        [switch]$EnableRemediationTelemetry,

        [Parameter(Mandatory=$false)]
        [string]$PythonExecutable = "python",

        [Parameter(Mandatory=$false)]
        [string]$AIEngineScriptPath,

        [Parameter(Mandatory=$false)]
        [string]$AIModelDirectory,

        [Parameter(Mandatory=$false)]
        [string]$AIConfigPath,

        [Parameter(Mandatory=$false)]
        [string]$RetrainExportPath,

        [Parameter(Mandatory=$false)]
        [switch]$ConsumeRetrainQueue,

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\StartAIRemediationWorkflow_Activity.log"
    )

    # --- Logging Function (for script activity) ---
    function Write-ActivityLog {
        param (
            [string]$Message,
                [Parameter(Mandatory=$false)]
                [string]$IssuePatternDefinitionsPath,

                [Parameter(Mandatory=$false)]
                [string]$RemediationRulesPath,
            [string]$Level = "INFO", # INFO, WARNING, ERROR, DEBUG
            [string]$Path = $LogPath
        )
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $logEntry = "[$timestamp] [$Level] $Message"
        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) { $Path } elseif (-not [string]::IsNullOrWhiteSpace($LogPath)) { $LogPath } else { $null }

        try {
            if (-not $targetPath) { Write-Verbose $logEntry; return }

            if ($WhatIfPreference) { Write-Verbose $logEntry; return }

            $parentPath = Split-Path $targetPath -Parent
            if (-not (Test-Path $parentPath -PathType Container)) {
                New-Item -ItemType Directory -Path $parentPath -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -Path $targetPath -Value $logEntry -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            Write-Warning "ACTIVITY_LOG_FAIL: Failed to write to activity log file $Path. Error: $($_.Exception.Message). Logging to console instead."
            Write-Verbose $logEntry
        }
    }

    function Invoke-RemediationOutcomeTelemetry {
        param(
            [Parameter(Mandatory = $true)][hashtable]$Payload,
            [Parameter(Mandatory = $true)][string]$ServerNameResolved
        )

        if (-not $EnableRemediationTelemetry) { return $null }

        $enginePath = $AIEngineScriptPath
        if (-not $enginePath) {
            # The module sets PythonRoot for its installed or repository layout (AR-23). This file
            # dot-sourced on its own falls back to the repository's src\Python beside it.
            $pythonRoot = Get-Variable -Name PythonRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            if (-not $pythonRoot) { $pythonRoot = Join-Path $PSScriptRoot '..\..\Python' }
            $enginePath = [System.IO.Path]::GetFullPath((Join-Path $pythonRoot 'invoke_ai_engine.py'))
        }

        if (-not (Test-Path $enginePath -PathType Leaf)) {
            Write-ActivityLog "Remediation telemetry skipped; invoke_ai_engine.py not found at '$enginePath'." -Level "WARNING"
            return $null
        }

        $pythonPath = $PythonExecutable
        if (-not $pythonPath) { $pythonPath = "python" }
        # A batch-file interpreter would hand the payload to cmd.exe, which does not honour the argument
        # quoting (PR-51, PR-117): refuse it before anything starts, and launch exactly the resolved file.
        try {
            $pythonPath = Resolve-NativeExecutable -Name $pythonPath
        } catch {
            Write-ActivityLog "Remediation telemetry skipped; $($_.Exception.Message)" -Level "WARNING"
            return $null
        }

        # AR-63 (PR-66): the engine unpickles the model files, and unpickling runs code, so the model
        # directory (-AIModelDirectory, or models_placeholder beside the engine) is checked by
        # utils\Test-ModelDirectoryTrust.ps1 before the engine starts; -AIModelDirectory, and a default
        # directory that exists, reach the engine as the full path that was checked. Only one result object whose Status is Trusted or Missing with a path,
        # or NotChecked, lets the engine start; any other result is a refusal, which skips telemetry.
        $modelDirectoryGiven = -not [string]::IsNullOrWhiteSpace($AIModelDirectory)
        $modelDirectory = if ($modelDirectoryGiven) { $AIModelDirectory } else {
            [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($enginePath), 'models_placeholder')
        }
        $modelDirectoryTrust = Test-ModelDirectoryTrust -Path $modelDirectory
        $trustStatus = ''
        $trustPath = ''
        $trustReason = "the model directory check gave no usable result for '$modelDirectory'."
        # A hashtable, a string or several results carry no Status property here, so they refuse.
        if ($null -ne $modelDirectoryTrust) {
            $statusProperty = $modelDirectoryTrust.PSObject.Properties['Status']
            $pathProperty = $modelDirectoryTrust.PSObject.Properties['Path']
            $reasonProperty = $modelDirectoryTrust.PSObject.Properties['Reason']
            if ($null -ne $statusProperty) { $trustStatus = [string]$statusProperty.Value }
            if ($null -ne $pathProperty) { $trustPath = [string]$pathProperty.Value }
            if ($null -ne $reasonProperty -and -not [string]::IsNullOrWhiteSpace([string]$reasonProperty.Value)) { $trustReason = [string]$reasonProperty.Value }
        }
        $trustNotChecked = [string]::Equals($trustStatus, 'NotChecked', [System.StringComparison]::Ordinal)
        $trustLaunchable = ([string]::Equals($trustStatus, 'Trusted', [System.StringComparison]::Ordinal) -or
            [string]::Equals($trustStatus, 'Missing', [System.StringComparison]::Ordinal)) -and -not [string]::IsNullOrWhiteSpace($trustPath)
        if (-not ($trustLaunchable -or $trustNotChecked)) {
            Write-ActivityLog "Remediation telemetry skipped; AI model directory refused: $trustReason" -Level "WARNING"
            return $null
        }

        $payloadJson = $null
        try {
            $payloadJson = $Payload | ConvertTo-Json -Depth 8 -Compress
        } catch {
            Write-ActivityLog "Failed to serialize remediation payload for telemetry: $($_.Exception.Message)" -Level "WARNING"
            return $null
        }

        $stdOutPath = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "ai-remediation-out-$([guid]::NewGuid()).json")
        $stdErrPath = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "ai-remediation-err-$([guid]::NewGuid()).log")

        # -u is Python's option, so it goes before the script path. The values are passed unquoted and
        # quoted once for the C runtime's argv rules, so a quote, a space or a trailing backslash stays
        # inside its argument (AR-17).
        $argv = @('-u', $enginePath, '--servername', $ServerNameResolved, '--analysistype', 'Full',
            '--remediationoutcomejson', $payloadJson)
        if ($trustNotChecked) {
            if ($modelDirectoryGiven) { $argv += @('--modeldir', $AIModelDirectory) }
        }
        elseif ($modelDirectoryGiven -or [string]::Equals($trustStatus, 'Trusted', [System.StringComparison]::Ordinal)) {
            $argv += @('--modeldir', $trustPath)
        }
        if ($AIConfigPath) { $argv += @('--configpath', $AIConfigPath) }
        if ($RetrainExportPath) { $argv += @('--exportretrainpath', $RetrainExportPath) }
        if ($ConsumeRetrainQueue) { $argv += '--consumeexportqueue' }

        try {
            $arguments = ConvertTo-NativeArgumentString -Argument $argv
        } catch {
            Write-ActivityLog "Remediation telemetry skipped; its arguments could not be quoted: $($_.Exception.Message)" -Level "WARNING"
            return $null
        }

        try {
            $process = Start-Process -FilePath $pythonPath -ArgumentList $arguments -Wait -NoNewWindow -PassThru -RedirectStandardOutput $stdOutPath -RedirectStandardError $stdErrPath -ErrorAction Stop
        } catch {
            Write-ActivityLog "Remediation telemetry dispatch failed: $($_.Exception.Message)" -Level "WARNING"
            return $null
        }

        $stdOut = -join (Get-Content -Path $stdOutPath -Encoding UTF8 -ErrorAction SilentlyContinue)
        # No -Encoding: Python can write this stream in the ANSI code page, which 5.1 reads by default.
        $stdErr = -join (Get-Content -Path $stdErrPath -ErrorAction SilentlyContinue)
        Remove-Item -Path $stdOutPath, $stdErrPath -ErrorAction SilentlyContinue

        if ($process.ExitCode -ne 0) {
            Write-ActivityLog "AI engine returned non-zero exit while recording remediation outcome. ExitCode: $($process.ExitCode). Stderr: $stdErr" -Level "WARNING"
            return $null
        }

        if ([string]::IsNullOrWhiteSpace($stdOut)) {
            Write-ActivityLog "AI engine returned empty output while recording remediation outcome." -Level "WARNING"
            return $null
        }

        try {
            return $stdOut | ConvertFrom-Json -ErrorAction Stop
        } catch {
            Write-ActivityLog "Failed to parse AI engine response for remediation telemetry. Output: $stdOut" -Level "WARNING"
            return $null
        }
    }

    # The engine's remediationOutcomeInput schema requires a boolean 'success' (AR-35). Only the
    # Status 'Success' counts, compared ordinally and ignoring case (the learner's 'outcome' fallback
    # lowercases). [string] turns $null into '' and a two-item array into 'A B', neither of which is 'Success'.
    function Get-RemediationSuccessFlag {
        param([Parameter(Mandatory = $true)][AllowNull()]$Status)
        return [string]::Equals([string]$Status, 'Success', [System.StringComparison]::OrdinalIgnoreCase)
    }

    # Recommendations, executor results and action plans come from rule files and stage files and may omit optional
    # fields. Under the module's Set-StrictMode -Version Latest a dot-read of a missing field throws, so these are read
    # by name: $null when absent, otherwise the stored value (the comma keeps an array an array).
    $readField = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { if ($o.Contains($n)) { , $o[$n] } else { $null } } elseif ($o.PSObject.Properties[$n]) { , $o.PSObject.Properties[$n].Value } else { $null } }

    $workflowStartTime = Get-Date
    Write-ActivityLog "Starting AI Remediation Workflow at $workflowStartTime. Mode: $RemediationMode. InputData count: $($InputData.Count)."

    $serverNameResolved = if (-not [string]::IsNullOrWhiteSpace($ServerName)) {
        $ServerName
    } elseif ($InputData -and $InputData.Count -gt 0 -and $InputData[0].PSObject.Properties['Name']) {
        $InputData[0].Name
    } elseif ($InputData -and $InputData.Count -gt 0 -and $InputData[0].PSObject.Properties['ServerName']) {
        $InputData[0].ServerName
    } else {
        "UnknownServer"
    }

    # --- Stage file paths: under this file's folder (or -ScriptRootOverride), or each stage's -...Path override ---
    $workflowScriptRoot = if (-not [string]::IsNullOrWhiteSpace($ScriptRootOverride)) { $ScriptRootOverride } else { $PSScriptRoot }

    # Each stage runs from its own file (see the help's DESCRIPTION for the folders). A file is loaded only when its
    # path is a .ps1 file without the characters * ? [ ] or ` (on Windows PowerShell 5.1 a dot-source of a '[x]' path
    # runs a file in 'x', and of a '`[x`]' path a file in '[x]'), and its parsed text holds one statement, the stage's
    # function, with no param, begin, process, dynamicparam or clean block, no trap, using or #requires statement and no
    # parse error. The file is then dot-sourced by its path, so execution policy (AllSigned, RemoteSigned) applies as to
    # any script, into this function's scope, so a same-named function elsewhere in the session is not used. A stage is
    # loaded once per run.
    # This script block is dot-sourced, so it runs in this scope; it returns $true when the stage is loaded.
    $loadedStageFiles = @{}
    $importWorkflowStage = {
        param([string]$stageCommandName, [string]$stageFilePath)
        if ($loadedStageFiles.ContainsKey($stageCommandName)) { return $loadedStageFiles[$stageCommandName] }
        $stageLoaded = $false
        $stageAst = $null
        $stageErrors = $null
        $stageRefusal = $null
        try {
            $stageFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($stageFilePath)
            if ([System.IO.File]::Exists($stageFull)) {
                if ($stageFull.IndexOfAny([char[]]'*?[]`') -ge 0) {
                    $stageRefusal = 'its path holds wildcard or escape characters'
                } elseif (-not [string]::Equals([System.IO.Path]::GetExtension($stageFull), '.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $stageRefusal = 'it is not a .ps1 file'
                } else {
                    $stageTokens = $null
                    $stageAst = [System.Management.Automation.Language.Parser]::ParseFile($stageFull, [ref]$stageTokens, [ref]$stageErrors)
                }
            }
        } catch {
            $stageAst = $null
            $stageRefusal = "it could not be read: $($_.Exception.Message)"
        }
        if ($null -ne $stageAst) {
            $stageStatements = @(if ($stageAst.EndBlock) { $stageAst.EndBlock.Statements })
            $stageClean = $stageAst.PSObject.Properties['CleanBlock']
            $stageShapeOk = (@($stageErrors).Count -eq 0) -and
                ($null -eq $stageAst.ParamBlock) -and
                ($null -eq $stageAst.BeginBlock) -and
                ($null -eq $stageAst.ProcessBlock) -and
                ($null -eq $stageAst.DynamicParamBlock) -and
                ($null -eq $stageClean -or $null -eq $stageClean.Value) -and
                (@($stageAst.UsingStatements).Count -eq 0) -and
                ($null -eq $stageAst.ScriptRequirements) -and
                ($null -eq $stageAst.EndBlock -or $null -eq $stageAst.EndBlock.Traps -or $stageAst.EndBlock.Traps.Count -eq 0) -and
                ($stageStatements.Count -eq 1) -and
                ($stageStatements[0] -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and
                [string]::Equals($stageStatements[0].Name, $stageCommandName, [System.StringComparison]::OrdinalIgnoreCase)
            if ($stageShapeOk) {
                try {
                    $null = . $stageFull
                    $stageLoaded = $true
                } catch {
                    $stageRefusal = "loading it failed: $($_.Exception.Message)"
                }
            } else {
                $stageRefusal = "it must hold only the function $stageCommandName"
            }
        }
        if ($stageRefusal) { Write-ActivityLog "Stage file '$stageFilePath' was not loaded: $stageRefusal" -Level "ERROR" }
        $loadedStageFiles[$stageCommandName] = $stageLoaded
        $stageLoaded
    }
    $PathConvertToAIFeatures = if (-not [string]::IsNullOrWhiteSpace($ConvertToAIFeaturesPath)) { $ConvertToAIFeaturesPath } else { Join-Path $workflowScriptRoot "ConvertTo-AIFeatures.ps1" }
    $PathGetAIRecommendations = if (-not [string]::IsNullOrWhiteSpace($GetAIRecommendationsPath)) { $GetAIRecommendationsPath } else { Join-Path $workflowScriptRoot "Get-AIRecommendations.ps1" }
    $PathFindIssuePatterns = if (-not [string]::IsNullOrWhiteSpace($FindIssuePatternsPath)) { $FindIssuePatternsPath } else { Join-Path $workflowScriptRoot "..\remediation\Find-IssuePatterns.ps1" }
    $PathGetRemediationAction = if (-not [string]::IsNullOrWhiteSpace($GetRemediationActionPath)) { $GetRemediationActionPath } else { Join-Path $workflowScriptRoot "..\remediation\Get-RemediationAction.ps1" }
    $PathStartRemediationAction = if (-not [string]::IsNullOrWhiteSpace($StartRemediationActionPath)) { $StartRemediationActionPath } else { Join-Path $workflowScriptRoot "..\remediation\Start-RemediationAction.ps1" }
    $PathGetValidationStep = if (-not [string]::IsNullOrWhiteSpace($GetValidationStepPath)) { $GetValidationStepPath } else { Join-Path $workflowScriptRoot "..\remediation\Get-ValidationStep.ps1" }
    $PathTestRemediationResult = if (-not [string]::IsNullOrWhiteSpace($TestRemediationResultPath)) { $TestRemediationResultPath } else { Join-Path $workflowScriptRoot "..\remediation\Test-RemediationResult.ps1" }

    # Map recommendation IDs to remediation action scaffolding
    $recommendationToActionMap = @{
        "REC_SVC001" = @{ RemediationActionId = "REM_ReviewServiceLogs"; ImplementationType = "Manual"; SuccessCriteria = "Logs reviewed and findings noted." }
        "REC_SVC002" = @{ RemediationActionId = "REM_VerifyServiceDependencies"; ImplementationType = "Manual"; SuccessCriteria = "Dependencies validated and running." }
        "REC_SVC003" = @{ RemediationActionId = "REM_RestartService_Generic"; ImplementationType = "Manual"; SuccessCriteria = "Service should be in 'Running' state after execution." }
        "REC_NET001" = @{ RemediationActionId = "REM_CheckNetAdapter"; ImplementationType = "Manual"; SuccessCriteria = "Network adapters report an Up status." }
        "REC_NET002" = @{ RemediationActionId = "REM_CheckDnsClient"; ImplementationType = "Manual"; SuccessCriteria = "DNS client configuration validated." }
        "REC_NET003" = @{ RemediationActionId = "REM_TestConnectivity"; ImplementationType = "Manual"; SuccessCriteria = "Connectivity to required endpoints confirmed." }
        "REC_APP001" = @{ RemediationActionId = "REM_InvestigateAppLogs"; ImplementationType = "Manual"; SuccessCriteria = "Application errors reduced after remediation." }
    }

    function Convert-RecommendationToAction {
        param(
            [Parameter(Mandatory = $true)]
            [pscustomobject]$Recommendation
        )

        $mapped = $recommendationToActionMap[$Recommendation.RecommendationId]
        $remediationId = if ($mapped) { $mapped.RemediationActionId } elseif (-not [string]::IsNullOrWhiteSpace($Recommendation.RecommendationId)) { "REM_$($Recommendation.RecommendationId)" } else { "REM_UNKNOWN" }
        if (-not $mapped) {
            Write-ActivityLog "No remediation mapping for RecommendationId '$($Recommendation.RecommendationId)'. Defaulting to manual action." -Level "WARNING"
        }

        $resolved = [PSCustomObject]@{
            RemediationActionId = $remediationId
            Title = $Recommendation.Title
            Description = $Recommendation.Description
            ImplementationType = if($mapped){$mapped.ImplementationType}else{"Manual"}
            TargetScriptPath = if($mapped -and $mapped.ContainsKey('TargetScriptPath')){$mapped['TargetScriptPath']}else{$null}
            TargetFunction = if($mapped -and $mapped.ContainsKey('TargetFunction')){$mapped['TargetFunction']}else{$null}
            ResolvedParameters = if($mapped -and $mapped.ContainsKey('ResolvedParameters') -and $mapped['ResolvedParameters']){$mapped['ResolvedParameters']}else{@{}}
            ConfirmationRequired = $true
            Impact = $Recommendation.Severity
            SuccessCriteria = if($mapped){$mapped.SuccessCriteria}else{"Manual verification required for $($Recommendation.RecommendationId)."}
        }
        return $resolved
    }

    # The text after the title in the question for a pattern action. A value can be raw event text: it is shown in
    # quotes, on one line, cut, and without a character that could end the quotes. The action itself is not changed.
    function Get-ActionParameterText {
        param($Action)

        $type = & $readField $Action 'ImplementationType'
        if ($type -isnot [string]) { return '' }
        # The executor takes the arguments from its allowlist, never from the rule.
        if ($type -ceq 'Executable') { return ' (arguments come from the allowlist)' }
        $parameters = & $readField $Action 'ResolvedParameters'
        if ($type -cne 'Manual' -or $parameters -isnot [System.Collections.IDictionary]) { return '' }

        # A copy of Test-SecretConfigName (Get-ArcAgentConfig.ps1) without 'certificate': CertificateName holds a thumbprint.
        $secretName = 'key|secret|password|passphrase|pwd|credential|creds|token|bearer|authorization|assertion|connectionstring|signature|protectedsettings|sasuri|sasurl'
        $shownTypes = [string], [bool], [byte], [sbyte], [int16], [uint16], [int], [uint32], [long], [uint64], [single], [double], [decimal], [bigint]
        $texts = foreach ($name in @($parameters.PSBase.Keys | Sort-Object)) { # PSBase, because Keys can be a parameter
            $value = $parameters[$name]
            $isShown = $true
            $items = foreach ($item in $value) {
                if ($null -eq $item) { '' }
                elseif ($item -is [datetime]) { $item.ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture) }
                elseif (@($shownTypes | Where-Object { $item -is $_ }).Count -gt 0) { [string]$item }
                else { $isShown = $false }
            }
            $plainName = $name -creplace '[\u0130\u0131]', 'i' -creplace '\u212A', 'k'
            $text = if ([regex]::IsMatch($plainName, $secretName, 'IgnoreCase, CultureInvariant')) { '[REDACTED]' }
            elseif ($value -is [string] -and $value.StartsWith('$InputContext.', [System.StringComparison]::Ordinal)) { 'not found in the input' }
            elseif (-not $isShown) { 'object, not shown' }
            else {
                $line = (@($items) -join ', ') -replace "[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}'\u2018-\u201B]", '?'
                if ($line.Length -gt 128) { "'$($line.Substring(0, 128))'..." } else { "'$line'" }
            }
            $label = $name -replace '[^\w.-]', '?'
            if ($label.Length -gt 64) { $label = $label.Substring(0, 64) }
            "$label = $text"
        }
        if ($texts) { return " ($(@($texts) -join '; '))" }
        return ''
    }

    # --- Workflow Variables ---
    $loadedModel = $null
    $isModelLoaded = $false
    $features = @()
    $predictions = @() # Array of prediction result objects
    $highConfidencePredictions = @()
    $recommendationsOutput = @() # Array of objects, each with InputItem and Recommendations array
    $patternMatches = @()
    $patternDerivedActions = [System.Collections.ArrayList]::new()
    $remediationsAttempted = [System.Collections.ArrayList]::new()
    $remediationResults = [System.Collections.ArrayList]::new()
    $remediationTelemetry = [System.Collections.ArrayList]::new()
    $validationReports = [System.Collections.ArrayList]::new()
    $overallStatus = "Started"
    # The finally block reads these to build the summary; set here so an early failure still returns it under the
    # module's Set-StrictMode -Version Latest (an unset variable throws there).
    $totalRecommendedActions = [int]0
    $validationFailuresCount = 0
    $validationPassedCount = 0
    $pendingRetrainRequests = @()
    $aiRecommenderResponses = @()

    try {
        # Telemetry quotes the engine's arguments with ConvertTo-NativeArgumentString (AR-17), checks
        # the interpreter with Resolve-NativeExecutable (PR-117) and the model directory with
        # Test-ModelDirectoryTrust (PR-66). This file is dot-sourced on its own as well as loaded by the
        # module, so it loads the helpers itself, and a missing helper stops the workflow here, before
        # any remediation action runs.
        if ($EnableRemediationTelemetry) {
            foreach ($helperName in 'ConvertTo-NativeArgumentString.ps1', 'Resolve-NativeExecutable.ps1', 'Test-ModelDirectoryTrust.ps1') {
                $telemetryHelper = Join-Path $PSScriptRoot "..\utils\$helperName"
                if (-not (Test-Path -LiteralPath $telemetryHelper -PathType Leaf)) {
                    Write-ActivityLog "Remediation telemetry needs '$telemetryHelper', which was not found." -Level "ERROR"
                    throw "Dependency script missing."
                }
                . $telemetryHelper
            }
        }

        # A rule file the caller names decides which actions run and how they are checked. A stage that cannot load one
        # logs it and goes on without it, so each named file is checked here, before any stage runs, and a file that
        # fails stops the run (PR-141). The parser's message is left out: on Windows PowerShell 5.1 it holds file text.
        foreach ($ruleFile in @(
                @{ Parameter = 'IssuePatternDefinitionsPath'; Path = $IssuePatternDefinitionsPath; Root = 'issuePatterns' }
                @{ Parameter = 'RecommendationRulesPath'; Path = $RecommendationRulesPath; Root = 'rules' }
                @{ Parameter = 'RemediationRulesPath'; Path = $RemediationRulesPath; Root = 'remediationRules' }
                @{ Parameter = 'ValidationRulesPath'; Path = $ValidationRulesPath; Root = 'validationRules' }
            )) {
            if ([string]::IsNullOrWhiteSpace($ruleFile.Path)) { continue }
            $ruleFileProblem = 'it could not be read'
            try {
                # -Path, not -LiteralPath, because the stages read the file that way.
                if (-not (Test-Path -Path $ruleFile.Path -PathType Leaf)) {
                    $ruleFileProblem = 'it was not found'
                } elseif (@(Resolve-Path -Path $ruleFile.Path).Count -gt 1) {
                    $ruleFileProblem = 'it matches more than one file or folder'
                } else {
                    $ruleFileText = -join (Get-Content -Path $ruleFile.Path -Encoding UTF8 -Raw -ErrorAction Stop) # '' for an empty file
                    if (-not $ruleFileText.TrimStart().StartsWith('{', [System.StringComparison]::Ordinal)) {
                        # Read from the text: PowerShell 7 unwraps a one-element array while parsing.
                        $ruleFileProblem = 'its text does not start with {, and it must hold one JSON object'
                    } else {
                        $ruleFileProblem = 'it is not valid JSON'
                        $ruleFileRoot = (ConvertFrom-Json -InputObject $ruleFileText -ErrorAction Stop).PSObject.Properties[$ruleFile.Root]
                        $ruleFileProblem = "it has no list with entries under '$($ruleFile.Root)'"
                        # A stage fails on a root value such as a string, or matches nothing with it, and the run goes on.
                        if ($ruleFileRoot -and $ruleFileRoot.Value -is [array] -and $ruleFileRoot.Value) { $ruleFileProblem = $null }
                    }
                }
            } catch {
                Write-Verbose "The check of -$($ruleFile.Parameter) ended with $($_.Exception.GetType().Name)."
            }
            if ($ruleFileProblem) {
                $ruleFileMessage = "-$($ruleFile.Parameter) '$($ruleFile.Path)' cannot be used: $ruleFileProblem. The workflow stops before any stage runs."
                Write-Warning $ruleFileMessage # -WhatIf suppresses the log line
                Write-ActivityLog $ruleFileMessage -Level "ERROR"
                throw 'A named rule file cannot be used.'
            }
        }

        # --- Step 1: AI model ---
        # Model loading is not wired into this workflow (PR-50): predictions choose no action here, and loading a model
        # would deserialize a caller-supplied file. -AIModelNameOrPath is accepted and ignored with one warning.
        if (-not [string]::IsNullOrWhiteSpace($AIModelNameOrPath)) {
            Write-ActivityLog "Step 1: -AIModelNameOrPath is not used: model loading is not wired into this workflow; continuing without predictions." -Level "WARNING"
        } else {
            Write-ActivityLog "Step 1: Skipped - No AIModelNameOrPath provided."
        }

        # --- Step 2: Convert Input to Features ---
        Write-ActivityLog "Step 2: Converting InputData to AI Features."
        if (-not (. $importWorkflowStage 'ConvertTo-AIFeatures' $PathConvertToAIFeatures)) { Write-ActivityLog "ConvertTo-AIFeatures.ps1 not found at $PathConvertToAIFeatures" -Level "ERROR"; throw "Dependency script missing." }
        try {
            $convertParams = @{ InputData = $InputData; LogPath = $LogPath }
            if (-not [string]::IsNullOrWhiteSpace($FeatureDefinitionPath)) { $convertParams.FeatureDefinition = $FeatureDefinitionPath }
            $features = @(ConvertTo-AIFeatures @convertParams)
            Write-ActivityLog "Converted $($InputData.Count) input items to $($features.Count) feature sets."
        } catch {
            Write-ActivityLog "Error during ConvertTo-AIFeatures: $($_.Exception.Message). Cannot proceed without features." -Level "FATAL"
            throw "Feature conversion failed." # Critical step
        }

        # --- Step 2a: Detect patterns for rule-based remediation ---
        if ($InputData.Count -gt 0 -and (. $importWorkflowStage 'Find-IssuePatterns' $PathFindIssuePatterns)) {
            try {
                $patternParams = @{ InputData = $InputData; LogPath = $LogPath }
                if (-not [string]::IsNullOrWhiteSpace($IssuePatternDefinitionsPath)) { $patternParams.IssuePatternDefinitionsPath = $IssuePatternDefinitionsPath }
                $patternMatches = @(Find-IssuePatterns @patternParams)
                Write-ActivityLog "Pattern detection produced $($patternMatches.Count) matches." -Level "INFO"
            } catch {
                Write-ActivityLog "Pattern detection failed: $($_.Exception.Message)" -Level "WARNING"
            }
        } else {
            Write-ActivityLog "Step 2a: Skipped pattern detection (no input or script missing)." -Level "DEBUG"
        }

        # --- Step 3: AI predictions: not wired (see Step 1) ---
        Write-ActivityLog "Step 3: Skipped - no AI model is loaded."

        # --- Step 4: Get AI Recommendations ---
        # Input for recommendations could be $features, $predictions, or even $InputData if its items have a PatternName
        # @() keeps one item an array: .Count on a single object throws on Windows PowerShell 5.1 under StrictMode.
        $inputForRecommendations = @(if ($features.Count -gt 0) { $features } else { $InputData }) # Simplified choice

        if ($inputForRecommendations.Count -gt 0) {
            Write-ActivityLog "Step 4: Getting AI Recommendations. Using $($inputForRecommendations.Count) items as input for recommendations."
            if (-not (. $importWorkflowStage 'Get-AIRecommendations' $PathGetAIRecommendations)) { Write-ActivityLog "Get-AIRecommendations.ps1 not found at $PathGetAIRecommendations" -Level "ERROR"; throw "Dependency script missing." }
            try {
                $recoParams = @{ InputFeatures = $inputForRecommendations; LogPath = $LogPath }
                if (-not [string]::IsNullOrWhiteSpace($RecommendationRulesPath)) { $recoParams.RecommendationRulesPath = $RecommendationRulesPath }
                $recommendationsOutput = @(Get-AIRecommendations @recoParams)
                Write-ActivityLog "Retrieved recommendations for $($recommendationsOutput.Count) input items."
            } catch {
                Write-ActivityLog "Error during Get-AIRecommendations: $($_.Exception.Message)." -Level "ERROR"
            }
        } else {
            Write-ActivityLog "Step 4: Skipped - No suitable input for recommendations."
        }

        # --- Step 4a: Resolve remediation actions from pattern matches ---
        if ($patternMatches.Count -gt 0) {
            if (. $importWorkflowStage 'Get-RemediationAction' $PathGetRemediationAction) {
                try {
                    $patternDerivedActions = @(Get-RemediationAction -InputObject $patternMatches -RemediationRulesPath $RemediationRulesPath -MaxActionsPerInput 1 -LogPath $LogPath)
                    Write-ActivityLog "Resolved $($patternDerivedActions.Count) remediation action plans from pattern matches." -Level "INFO"
                } catch {
                    Write-ActivityLog "Get-RemediationAction failed for pattern matches: $($_.Exception.Message)" -Level "WARNING"
                }
            } else {
                Write-ActivityLog "Get-RemediationAction.ps1 not found at $PathGetRemediationAction; using direct pattern-to-action fallback." -Level "WARNING"
                foreach ($pm in $patternMatches) {
                    $suggestedId = & $readField $pm 'SuggestedRemediationId'
                    $matchedId = & $readField $pm 'MatchedIssueId'
                    $matchedText = & $readField $pm 'MatchedIssueDescription'
                    $fallbackActionId = if ($suggestedId) { $suggestedId } elseif ($matchedId) { "REM_$matchedId" } else { "REM_UNKNOWN" }
                    $patternDerivedActions.Add([PSCustomObject]@{
                        InputContext = $pm
                        SuggestedActions = @([PSCustomObject]@{
                            RemediationActionId = $fallbackActionId
                            Title = if ($matchedText) { $matchedText } else {"Pattern-based remediation"}
                            Description = "Auto-generated remediation for matched issue pattern."
                            ImplementationType = "Manual"
                            TargetScriptPath = $null
                            TargetFunction = $null
                            ResolvedParameters = @{}
                            ConfirmationRequired = $true
                            Impact = & $readField $pm 'PatternSeverity'
                            SuccessCriteria = "Operator confirms resolution."
                        })
                        Timestamp = (Get-Date -Format o)
                    }) | Out-Null
                }
            }
        }

        # --- Step 5: Process Recommendations and Attempt Remediation ---
        Write-ActivityLog "Step 5: Processing Recommendations and Attempting Remediation (Mode: $RemediationMode)."
        if ($recommendationsOutput.Count -gt 0) {
            foreach ($recoPackage in $recommendationsOutput) { # Each $recoPackage has InputItem and Recommendations array
                Write-ActivityLog "Input Item: $($recoPackage.InputItem | Out-String -Width 100)" -Level "DEBUG"
                $recommendationList = @($recoPackage.Recommendations)
                foreach ($recAction in $recommendationList) {
                    if (-not $recAction) { continue }
                    # A rule's ThenRecommend item may omit any of these fields; read each by name once.
                    $recAction = [PSCustomObject]@{
                        RecommendationId = & $readField $recAction 'RecommendationId'
                        Title            = & $readField $recAction 'Title'
                        Description      = & $readField $recAction 'Description'
                        Severity         = & $readField $recAction 'Severity'
                        Confidence       = & $readField $recAction 'Confidence'
                    }
                    Write-ActivityLog "Considering Recommendation: '$($recAction.Title)' (ID: $($recAction.RecommendationId), Severity: $($recAction.Severity), Confidence: $($recAction.Confidence))"

                    $attemptAction = $false
                    if ($RemediationMode -eq 'Automatic') {
                        Write-ActivityLog "Automatic mode: Action for '$($recAction.Title)' will be attempted."
                        $attemptAction = $true
                    } elseif ($RemediationMode -eq 'Assisted') {
                        if ($PSCmdlet.ShouldProcess("User for approval of: $($recAction.Title) - $($recAction.Description)", "Apply Remediation")) {
                             # Using Read-Host for actual prompt in non-interactive or test if ShouldProcess isn't enough
                             $choice = Read-Host -Prompt "Apply remediation: '$($recAction.Title)'? (y/n)"
                             if ($choice -eq 'y') {
                                 Write-ActivityLog "User approved action for '$($recAction.Title)'."
                                 $attemptAction = $true
                             } else {
                                 Write-ActivityLog "User SKIPPED action for '$($recAction.Title)'."
                                 $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "SkippedByUser" }) | Out-Null
                             }
                        } else {
                             Write-ActivityLog "Action for '$($recAction.Title)' SKIPPED due to ShouldProcess (-WhatIf)."
                             $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "SkippedWhatIf" }) | Out-Null
                        }
                    }

                    if ($attemptAction) {
                        Write-ActivityLog "Attempting to execute action for recommendation: '$($recAction.Title)' (ID: $($recAction.RecommendationId))"
                        if (-not (. $importWorkflowStage 'Start-RemediationAction' $PathStartRemediationAction)) { Write-ActivityLog "Start-RemediationAction.ps1 not found at $PathStartRemediationAction" -Level "ERROR"; $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "FailedDependencyMissing" }) | Out-Null; continue }
                        # AGENTS gate 9: an action runs only when its validation can run (fail closed).
                        if (-not ((. $importWorkflowStage 'Get-ValidationStep' $PathGetValidationStep) -and (. $importWorkflowStage 'Test-RemediationResult' $PathTestRemediationResult))) { Write-ActivityLog "Validation stages not loaded ($PathGetValidationStep, $PathTestRemediationResult); action for '$($recAction.RecommendationId)' not run." -Level "ERROR"; $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "FailedDependencyMissing" }) | Out-Null; continue } # recommendation path
                        $actionPlan = Convert-RecommendationToAction -Recommendation $recAction
                        if (-not $actionPlan) {
                            $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "FailedMapping" }) | Out-Null
                            continue
                        }

                        $validationReport = $null

                        try {
                            $actionResult = Start-RemediationAction -ApprovedAction $actionPlan -LogPath $LogPath # recommendation path
                            if ($null -eq $actionResult) { throw 'Start-RemediationAction returned no result.' } # recommendation path
                            $remediationResults.Add($actionResult) | Out-Null
                            $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = $actionResult.Status; RemediationActionId = $actionResult.RemediationActionId }) | Out-Null
                        } catch {
                            Write-ActivityLog "Failed to execute remediation for '$($recAction.Title)'. Error: $($_.Exception.Message)" -Level "ERROR"
                            $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $recAction.Title; RecommendationId = $recAction.RecommendationId; Status = "FailedExecution" }) | Out-Null
                            $actionResult = $null
                        }

                        # Attempt validation when an action ran and validation hooks are available
                        if ($actionResult -and (. $importWorkflowStage 'Get-ValidationStep' $PathGetValidationStep) -and (. $importWorkflowStage 'Test-RemediationResult' $PathTestRemediationResult)) { # recommendation path
                            try {
                                $validationSteps = @(Get-ValidationStep -RemediationAction $actionPlan -ValidationRulesPath $ValidationRulesPath -LogPath $LogPath) # recommendation path
                                if ($validationSteps.Count -gt 0) {
                                    $validationReport = Test-RemediationResult -ValidationSteps $validationSteps -RemediationActionResult $actionResult -LogPath $LogPath # recommendation path
                                    if ($validationReport) { $validationReports.Add($validationReport) | Out-Null }
                                } else {
                                    Write-ActivityLog "No validation steps generated for action '$($actionPlan.RemediationActionId)'" -Level "INFO"
                                }
                            } catch {
                                Write-ActivityLog "Validation failed for action '$($actionPlan.RemediationActionId)'. Error: $($_.Exception.Message)" -Level "ERROR"
                            }
                        } else {
                            Write-ActivityLog "Validation not attempted; scripts missing or action result unavailable for '$($recAction.RecommendationId)'." -Level "DEBUG"
                        }

                        if ($actionResult) {
                            $telemetryPayload = @{
                                server_name = $serverNameResolved
                                timestamp = (Get-Date).ToString("o")
                                error_type = if ($recAction.RecommendationId) { $recAction.RecommendationId } else { "UnknownError" }
                                action = $actionPlan.RemediationActionId
                                outcome = $actionResult.Status
                                success = Get-RemediationSuccessFlag -Status $actionResult.Status
                                context = @{
                                    recommendation_title = $recAction.Title
                                    severity = $recAction.Severity
                                    confidence = $recAction.Confidence
                                    implementation_type = $actionPlan.ImplementationType
                                    validation_status = if ($validationReport) { $validationReport.OverallValidationStatus } else { $null }
                                    output = & $readField $actionResult 'Output' # recommendation path
                                    errors = & $readField $actionResult 'Errors' # recommendation path
                                }
                            }

                            $telemetryResponse = Invoke-RemediationOutcomeTelemetry -Payload $telemetryPayload -ServerNameResolved $serverNameResolved
                            if ($telemetryResponse) { $remediationTelemetry.Add($telemetryResponse) | Out-Null }
                        }
                    }
                }
            }
        } else {
            Write-ActivityLog "No recommendations generated to process."
        }

        # --- Step 5b: Process pattern-derived remediation actions ---
        if ($patternDerivedActions.Count -gt 0) {
            foreach ($plan in $patternDerivedActions) {
                $patternContext = $plan.InputContext
                $sourceId = 'Pattern'
                foreach ($contextId in (& $readField $patternContext 'MatchedIssueId'), (& $readField $patternContext 'IssueId')) {
                    if (-not [string]::IsNullOrWhiteSpace($contextId)) { $sourceId = $contextId; break }
                }
                $planActions = & $readField $plan 'SuggestedActions'
                foreach ($actionPlan in $planActions) {
                    if ($null -eq $actionPlan) { continue }
                    $attemptAction = $false
                    $titleForLog = if ($actionPlan.Title) { $actionPlan.Title } else { $actionPlan.RemediationActionId }

                    if ($RemediationMode -eq 'Automatic') {
                        $attemptAction = $true
                    } elseif ($RemediationMode -eq 'Assisted') {
                        if ($PSCmdlet.ShouldProcess("User for approval of: $titleForLog", "Apply Remediation")) {
                            $choice = Read-Host -Prompt "Apply remediation: '$titleForLog'$(Get-ActionParameterText $actionPlan)? (y/n)"
                            if ($choice -eq 'y') { $attemptAction = $true }
                            else { $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = "SkippedByUser" }) | Out-Null }
                        } else {
                            $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = "SkippedWhatIf" }) | Out-Null
                        }
                    }

                    if (-not $attemptAction) { continue }
                    if (-not (. $importWorkflowStage 'Start-RemediationAction' $PathStartRemediationAction)) { $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = "FailedDependencyMissing" }) | Out-Null; continue }
                    # AGENTS gate 9: an action runs only when its validation can run (fail closed).
                    if (-not ((. $importWorkflowStage 'Get-ValidationStep' $PathGetValidationStep) -and (. $importWorkflowStage 'Test-RemediationResult' $PathTestRemediationResult))) { Write-ActivityLog "Validation stages not loaded ($PathGetValidationStep, $PathTestRemediationResult); action for pattern '$sourceId' not run." -Level "ERROR"; $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = "FailedDependencyMissing" }) | Out-Null; continue } # pattern path

                    $validationReport = $null
                    $actionResult = $null
                    try {
                        $actionResult = Start-RemediationAction -ApprovedAction $actionPlan -LogPath $LogPath # pattern path
                        if ($null -eq $actionResult) { throw 'Start-RemediationAction returned no result.' } # pattern path
                        $remediationResults.Add($actionResult) | Out-Null
                        $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = $actionResult.Status; RemediationActionId = $actionResult.RemediationActionId }) | Out-Null
                    } catch {
                        Write-ActivityLog "Failed to execute remediation for pattern '$sourceId'. Error: $($_.Exception.Message)" -Level "ERROR"
                        $remediationsAttempted.Add([PSCustomObject]@{ RecommendationTitle = $titleForLog; RecommendationId = $sourceId; Status = "FailedExecution" }) | Out-Null
                    }

                    if ($actionResult -and (. $importWorkflowStage 'Get-ValidationStep' $PathGetValidationStep) -and (. $importWorkflowStage 'Test-RemediationResult' $PathTestRemediationResult)) { # pattern path
                        try {
                            $validationSteps = @(Get-ValidationStep -RemediationAction $actionPlan -ValidationRulesPath $ValidationRulesPath -LogPath $LogPath) # pattern path
                            if ($validationSteps.Count -gt 0) {
                                $validationReport = Test-RemediationResult -ValidationSteps $validationSteps -RemediationActionResult $actionResult -LogPath $LogPath # pattern path
                                if ($validationReport) { $validationReports.Add($validationReport) | Out-Null }
                            }
                        } catch {
                            Write-ActivityLog "Validation failed for pattern action '$($actionPlan.RemediationActionId)': $($_.Exception.Message)" -Level "ERROR"
                        }
                    }

                    if ($actionResult) {
                        $telemetryPayload = @{
                            server_name = $serverNameResolved
                            timestamp = (Get-Date).ToString("o")
                            error_type = $sourceId
                            action = $actionPlan.RemediationActionId
                            outcome = $actionResult.Status
                            success = Get-RemediationSuccessFlag -Status $actionResult.Status
                            context = @{
                                recommendation_title = $titleForLog
                                severity = $actionPlan.Impact
                                implementation_type = $actionPlan.ImplementationType
                                validation_status = if ($validationReport) { $validationReport.OverallValidationStatus } else { $null }
                                output = & $readField $actionResult 'Output' # pattern path
                                errors = & $readField $actionResult 'Errors' # pattern path
                            }
                        }
                        $telemetryResponse = Invoke-RemediationOutcomeTelemetry -Payload $telemetryPayload -ServerNameResolved $serverNameResolved
                        if ($telemetryResponse) { $remediationTelemetry.Add($telemetryResponse) | Out-Null }
                    }
                }
            }
        }

        # --- Step 6: Verify Remediation (Conceptual) ---
        Write-ActivityLog "Step 6: Remediation Verification (Conceptual)."
        if ($remediationsAttempted.Count -gt 0) {
            Write-ActivityLog "Validation reports captured: $($validationReports.Count). Remediation results captured: $($remediationResults.Count)."
        } else {
            Write-ActivityLog "No remediations were attempted, skipping verification."
        }

        # If validation was requested but produced no reports, surface as a failed validation artifact
        if (-not [string]::IsNullOrWhiteSpace($ValidationRulesPath) -and $remediationResults.Count -gt 0 -and $validationReports.Count -eq 0) {
            $fallbackValidation = [PSCustomObject]@{
                OverallValidationStatus = 'Failed'
                ValidationStepResults   = @()
                Notes                   = 'Validation requested but no validation reports were produced.'
            }
            $validationReports.Add($fallbackValidation) | Out-Null
            Write-ActivityLog "Validation rules were supplied but no validation reports were generated; marking validation as failed." -Level "WARNING"
        }

        $overallStatus = "Completed"
        $totalRecommendedActions = 0
        foreach ($pkg in $recommendationsOutput) {
            if ($pkg -and $pkg.Recommendations) { $totalRecommendedActions += @($pkg.Recommendations).Count }
        }

        $failedRemediations = @()
        if ($remediationResults) {
            $failedRemediations = @($remediationResults | Where-Object { $_.Status -eq 'Failed' -or $_.Status -eq 'FailedExecution' -or $_.Status -eq 'FailedDependencyMissing' })
        }
        if ($failedRemediations.Count -eq 0 -and $remediationsAttempted) {
            $failedRemediations = @($remediationsAttempted | Where-Object { $_.Status -eq 'Failed' -or $_.Status -eq 'FailedExecution' -or $_.Status -eq 'FailedDependencyMissing' })
        }

        if ($failedRemediations.Count -gt 0) {
            $overallStatus = "CompletedWithFailures"
        } elseif ($totalRecommendedActions -gt 0 -and ($remediationsAttempted.Count -lt $totalRecommendedActions)) {
            $overallStatus = "CompletedWithFailures"
        } elseif ($validationReports | Where-Object { $_.OverallValidationStatus -eq 'Failed' }) {
            $overallStatus = "CompletedWithValidationFailures"
        } elseif (-not $remediationsAttempted -or $remediationsAttempted.Count -eq 0) {
            $overallStatus = "CompletedNoRemediation"
        }

        $validationFailuresCount = 0
        $validationPassedCount = 0
        if ($validationReports) {
            $validationFailuresCount = @($validationReports | Where-Object { $_.OverallValidationStatus -eq 'Failed' }).Count
            $validationPassedCount = @($validationReports | Where-Object { $_.OverallValidationStatus -eq 'Passed' -or $_.OverallValidationStatus -eq 'Success' }).Count
        }

        $pendingRetrainRequests = @()
        $aiRecommenderResponses = @()
        if ($remediationTelemetry) {
            foreach ($resp in $remediationTelemetry) {
                # The engine's response object may lack these fields; under the module's StrictMode a missing one is read
                # through PSObject.Properties, never as a property.
                $retrainProperty = $resp.PSObject.Properties['pending_retrain_requests']
                if ($retrainProperty -and $retrainProperty.Value) { $pendingRetrainRequests += $retrainProperty.Value }
                if (($resp.PSObject.Properties['recommendations'] -and $resp.recommendations) -or
                    ($resp.PSObject.Properties['ai_recommendations'] -and $resp.ai_recommendations)) { $aiRecommenderResponses += $resp }
            }
        }
    }
    catch {
        Write-ActivityLog "A critical error occurred in the workflow: $($_.Exception.Message)" -Level "FATAL"
        Write-ActivityLog "Stack Trace: $($_.ScriptStackTrace)" -Level "DEBUG"
        $overallStatus = "FailedWithError"
        # Depending on the error, we might re-throw or just return the summary
        # throw $_ # Uncomment to make the whole workflow script throw on error
    }
    finally {
        $workflowEndTime = Get-Date
        Write-ActivityLog "AI Remediation Workflow finished at $workflowEndTime. Overall Status: $overallStatus."

        $summary = @{
            WorkflowStartTime      = $workflowStartTime
            WorkflowEndTime        = $workflowEndTime
            TotalDurationSeconds   = ($workflowEndTime - $workflowStartTime).TotalSeconds
            InputItemCount         = $InputData.Count
            AIModelUsedPath        = $AIModelNameOrPath
            AIModelLoaded          = $isModelLoaded
            FeaturesGeneratedCount = if($features){$features.Count}else{0}
            PatternMatchesCount    = if($patternMatches){$patternMatches.Count}else{0}
            PatternsDetected       = [int]@($patternMatches).Count
            ActionsResolved        = [int](@($patternDerivedActions | ForEach-Object { $planActions = & $readField $_ 'SuggestedActions'; if ($null -ne $planActions) { $planActions } }).Count + $totalRecommendedActions)
            ActionsExecuted        = [int]@($remediationResults).Count
            PredictionsMadeCount   = if($predictions){$predictions.Count}else{0}
            PredictionsHighConfidenceCount = if($highConfidencePredictions){$highConfidencePredictions.Count}else{0}
            RecommendationsOutputCount = if($recommendationsOutput){$recommendationsOutput.Count}else{0}
            RecommendationsTotalCount = $totalRecommendedActions
            PatternActionPlansCount = if($patternDerivedActions){$patternDerivedActions.Count}else{0}
            ActionsExecutedCount    = if($remediationResults){$remediationResults.Count}else{0}
            RemediationsAttempted  = $remediationsAttempted
            RemediationResults     = $remediationResults
            RemediationTelemetryResponses = $remediationTelemetry
            ValidationReports      = $validationReports
            ValidationPassedCount  = $validationPassedCount
            ValidationFailedCount  = $validationFailuresCount
            PendingRetrainRequestCount = $pendingRetrainRequests.Count
            PendingRetrainRequests = $pendingRetrainRequests
            AIRecommenderResponses = $aiRecommenderResponses
            OverallStatus          = $overallStatus
        }
        Write-ActivityLog "Workflow Summary: $($summary | Out-String)" -Level "DEBUG"
    }
    return [PSCustomObject]$summary
}
