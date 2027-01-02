# Test-RemediationResult.ps1
# This script executes defined validation steps to test the outcome of a remediation action.
# TODO: Implement full EventLogQuery (requires WorkspaceID, Az module).
# Remediation policy (PR-49): ScriptExecutionCheck and FunctionCall steps are refused; they report Failed with ActualResult 'RefusedByPolicy' and run nothing.

Function Test-RemediationResult {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory=$true)]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$ValidationSteps, # Array of objects from Get-ValidationStep.ps1

        [Parameter(Mandatory=$false)]
        [PSCustomObject]$RemediationActionResult, # Optional: output from Start-RemediationAction.ps1

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\TestRemediationResult_Activity.log"
    )

    # --- Logging Function (for script activity) ---
    function Write-ActivityLog {
        param (
            [string]$Message,
            [string]$Level = "INFO", # INFO, WARNING, ERROR, DEBUG
            [string]$Path = $LogPath
        )
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $logEntry = "[$timestamp] [$Level] $Message"

        try {
            if (-not (Test-Path (Split-Path $Path -Parent) -PathType Container)) {
                New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -Path $Path -Value $logEntry -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            Write-Warning "ACTIVITY_LOG_FAIL: Failed to write to activity log file $Path. Error: $($_.Exception.Message). Logging to console instead."
            Write-Verbose $logEntry
        }
    }

    Write-ActivityLog "Starting Test-RemediationResult script. Number of validation steps: $($ValidationSteps.Count)."

    if (-not $ValidationSteps -or $ValidationSteps.Count -eq 0) {
        Write-ActivityLog "No validation steps provided. Cannot perform test." -Level "WARNING"
        return @{ OverallValidationStatus = "SkippedNoSteps"; ValidationStepResults = @() }
    }

    # Ensure the step objects are modifiable and carry writable properties when sourced from ConvertFrom-Json
    $modifiableValidationSteps = @()
    foreach($s in $ValidationSteps){
        $copyHashtable = @{}
        $s.PSObject.Properties | ForEach-Object { $copyHashtable[$_.Name] = $_.Value }

        foreach ($propName in @('Status','Timestamp','ActualResult','Notes')) {
            if (-not $copyHashtable.ContainsKey($propName)) { $copyHashtable[$propName] = $null }
        }

        $modifiableValidationSteps += [PSCustomObject]$copyHashtable
    }


    foreach ($step in $modifiableValidationSteps) {
        Write-ActivityLog "Executing Validation Step: '$($step.ValidationStepId)' - Type: '$($step.ValidationType)' - Description: '$($step.Description)'"
        $step.Status = "InProgress"
        $step.Timestamp = Get-Date -Format o
        $stepError = $null

        try {
            switch ($step.ValidationType) {
                "ServiceStateCheck" {
                    $serviceName = $step.ValidationTarget
                    $expectedStatusStr = $step.ExpectedResult # e.g., "Running", "Stopped"

                    Write-ActivityLog "ServiceStateCheck: ServiceName='$serviceName', ExpectedStatus='$expectedStatusStr'"
                    $actualService = Get-Service -Name $serviceName -ErrorAction SilentlyContinue # Change to Stop to catch error below

                    if ($actualService) {
                        $step.ActualResult = $actualService.Status.ToString()
                        if ($actualService.Status.ToString() -eq $expectedStatusStr) {
                            $step.Status = "Success"
                            Write-ActivityLog "Service '$serviceName' is in expected state '$expectedStatusStr'."
                        } else {
                            $step.Status = "Failed"
                            Write-ActivityLog "Service '$serviceName' is in state '$($actualService.Status)', expected '$expectedStatusStr'." -Level "WARNING"
                        }
                    } else {
                        $step.Status = "Failed"
                        $step.ActualResult = "NotFound"
                        $stepError = "Service '$serviceName' not found."
                        Write-ActivityLog $stepError -Level "ERROR"
                    }
                }
                "EventLogQuery" {
                    $kqlQueryPlaceholder = $step.ValidationTarget
                    $expectedOutcome = $step.ExpectedResult # e.g., "EventFound"

                    Write-ActivityLog "EventLogQuery (Simulated): TargetQuery='$kqlQueryPlaceholder', ExpectedOutcome='$expectedOutcome'." -Level "INFO"
                    Write-ActivityLog "Actual KQL execution against Log Analytics is not implemented in this version. This step type requires manual verification or external scripting with Azure context." -Level "WARNING"
                    $step.Status = "RequiresManualCheck" # Or "NotImplemented"
                    $step.ActualResult = "NotImplemented_AzureContextRequired"
                }
                "ScriptExecutionCheck" {
                    # Refused by remediation policy (PR-49): validation rules may not run scripts.
                    $step.Status = "Failed"
                    $step.ActualResult = "RefusedByPolicy"
                    $stepError = "ScriptExecutionCheck validation steps are refused by remediation policy."
                    Write-ActivityLog "Validation step '$($step.ValidationStepId)': $stepError" -Level "WARNING"
                }
                "FunctionCall" {
                    # Refused by remediation policy (PR-49): validation rules may not call functions.
                    $step.Status = "Failed"
                    $step.ActualResult = "RefusedByPolicy"
                    $stepError = "FunctionCall validation steps are refused by remediation policy."
                    Write-ActivityLog "Validation step '$($step.ValidationStepId)': $stepError" -Level "WARNING"
                }
                "ManualCheck" {
                    Write-ActivityLog "ManualCheck required for StepID '$($step.ValidationStepId)': $($step.Description)" -Level "INFO"
                    $step.Status = "RequiresManualConfirmation"
                    $step.ActualResult = "PendingOperatorConfirmation"
                    # Optionally prompt:
                    # $manualConfirm = Read-Host "Was manual check '$($step.Description)' successful? (y/n)"
                    # if ($manualConfirm -eq 'y') { $step.Status = "Success"; $step.ActualResult = "OperatorConfirmedSuccess" }
                    # else { $step.Status = "Failed"; $step.ActualResult = "OperatorConfirmedFailure" }
                }
                default {
                    Write-ActivityLog "Unsupported ValidationType: '$($step.ValidationType)' for StepID '$($step.ValidationStepId)'." -Level "WARNING"
                    $step.Status = "NotImplemented"
                    $step.ActualResult = "UnsupportedValidationType"
                }
            }
        } catch {
            Write-ActivityLog "Error executing validation step '$($step.ValidationStepId)'. Error: $($_.Exception.Message)" -Level "ERROR"
            $step.Status = "FailedExecutionError"
            $step.ActualResult = "ExecutionError"
            $stepError = $_.Exception.Message
        }
        if($stepError){ $step.Notes = $stepError }

    } # End foreach step

    # Determine OverallValidationStatus
    $overallStatus = "Success"
    if ($modifiableValidationSteps | Where-Object { $_.Status -eq "Failed" -or $_.Status -eq "FailedExecutionError" }) {
        $overallStatus = "Failed"
    } elseif ($modifiableValidationSteps | Where-Object { $_.Status -eq "RequiresManualConfirmation" -or $_.Status -eq "NotImplemented" }) {
        $overallStatus = "RequiresManualActionOrNotImplemented"
    } elseif ($modifiableValidationSteps | Where-Object { $_.Status -eq "InProgress" -or $_.Status -eq "NotRun" }) { # Should not happen if all run
        $overallStatus = "PartialExecution"
    } elseif ((($modifiableValidationSteps | Where-Object { $_.Status -eq "Success" }) | Measure-Object).Count -eq $modifiableValidationSteps.Count) {
        $overallStatus = "Success" # All success
    } else { # Mix of success and manual/notimplemented
         $overallStatus = "PartialSuccessRequiresAttention"
    }


    Write-ActivityLog "Test-RemediationResult script finished. OverallValidationStatus: $overallStatus."

    return @{
        OverallValidationStatus = $overallStatus
        ValidationStepResults   = $modifiableValidationSteps
        ReportTimestamp         = Get-Date -Format o
    }
}
