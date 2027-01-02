# Get-RemediationAction.ps1
# This script determines appropriate remediation actions based on input issues or root cause analyses.
# TODO: Implement more sophisticated parameter resolution from input context.
# TODO: Add rule prioritization or conflict resolution if multiple rules match.

Function Get-RemediationAction {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory=$true)]
        [object[]]$InputObject, # Can be output from Find-IssuePatterns, items with PotentialRootCauses, or string IDs

        [Parameter(Mandatory=$false)]
        [string]$RemediationRulesPath,

        [Parameter(Mandatory=$false)]
        [int]$MaxActionsPerInput = 1,

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\GetRemediationAction_Activity.log"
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

    function Resolve-InputContextReference {
        param(
            [Parameter(Mandatory)]
            [object]$InputContext,

            [Parameter(Mandatory)]
            [string]$ReferencePath
        )

        if (-not $ReferencePath.StartsWith('$InputContext.')) {
            return $ReferencePath
        }

        $currentValue = $InputContext
        $pathSegments = $ReferencePath.Substring('$InputContext.'.Length).Split('.')

        foreach ($segment in $pathSegments) {
            if ($null -eq $currentValue) {
                throw "Cannot resolve '$ReferencePath' because '$segment' is null."
            }

            if ($currentValue -is [System.Collections.IDictionary]) {
                if (-not $currentValue.Contains($segment)) {
                    throw "Cannot resolve '$ReferencePath' because key '$segment' was not found."
                }
                $currentValue = $currentValue[$segment]
                continue
            }

            $property = $currentValue.PSObject.Properties[$segment]
            if ($null -eq $property) {
                throw "Cannot resolve '$ReferencePath' because property '$segment' was not found."
            }

            $currentValue = $property.Value
        }

        return $currentValue
    }

    Write-ActivityLog "Starting Get-RemediationAction script. InputObject count: $($InputObject.Count)."

    $remediationRules = @()

    if (-not [string]::IsNullOrWhiteSpace($RemediationRulesPath)) {
        Write-ActivityLog "Loading remediation rules from: $RemediationRulesPath"
        if (Test-Path $RemediationRulesPath -PathType Leaf) {
            try {
                $jsonContent = Get-Content -Path $RemediationRulesPath -Encoding UTF8 -Raw | ConvertFrom-Json -ErrorAction Stop
                if ($jsonContent.remediationRules) {
                    $remediationRules = $jsonContent.remediationRules
                    Write-ActivityLog "Successfully loaded $($remediationRules.Count) remediation rules from JSON file."
                } else {
                    Write-ActivityLog "Rules file '$RemediationRulesPath' does not contain a 'remediationRules' array at the root." -Level "WARNING"
                }
            } catch {
                Write-ActivityLog "Failed to load or parse remediation rules file '$RemediationRulesPath'. Error: $($_.Exception.Message)" -Level "ERROR"
            }
        } else {
            Write-ActivityLog "Remediation rules file not found at: $RemediationRulesPath" -Level "WARNING"
        }
    }

    if ($remediationRules.Count -eq 0) {
        Write-ActivityLog "Using hardcoded remediation rule definitions."
        $remediationRules = @(
            @{
                AppliesToId = "ServiceCrashUnexpected"
                RemediationActionId = "REM_RestartService_Generic"
                Title = "Restart impacted service"
                Description = "Restart the service that terminated unexpectedly and verify it reaches Running state."
                ImplementationType = "Manual"
                TargetFunction = ""
                Parameters = @{ ServiceName = '$InputContext.MatchedItem.ServiceName' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Service reports Running and dependent workloads recover."
            },
            @{
                AppliesToId = "ServiceRestartLoop"
                RemediationActionId = "REM_CheckServiceRecoveryOptions"
                Title = "Inspect service recovery options"
                Description = "Review failure actions, restart delay, and dependency health for a flapping service."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ ServiceName = '$InputContext.MatchedItem.ServiceName' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Service remains stable for multiple restart intervals."
            },
            @{
                AppliesToId = "RCA_ServiceCrash_Dependency"
                RemediationActionId = "REM_CheckServiceDependencies"
                Title = "Check and restart dependencies"
                Description = "Identify failed dependencies and bring them online before retrying the primary service."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ CrashedServiceName = '$InputContext.OriginalIssue.MatchedItem.ServiceName' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Dependencies and primary service are Running."
            },
            @{
                AppliesToId = "ExtensionInstallFailure"
                RemediationActionId = "REM_RetryExtensionDeployment"
                Title = "Retry extension deployment"
                Description = "Retry the failed Arc/guest extension with prerequisite checks (network, permissions, disk)."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ ExtensionName = '$InputContext.MatchedItem.ExtensionName' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Extension reports ProvisioningState=Succeeded."
            },
            @{
                AppliesToId = "ArcAgentDisconnected"
                RemediationActionId = "REM_RestartArcAgent"
                Title = "Restart Arc agent services"
                Description = "Restart himds/AzureConnectedMachineAgent and verify heartbeat recovery."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ Services = @('himds','AzureConnectedMachineAgent') }
                ConfirmationRequired = $true
                Impact = "High"
                SuccessCriteria = "Heartbeat events resume; resource status is Connected."
            },
            @{
                AppliesToId = "CertificateExpiringSoon"
                RemediationActionId = "REM_RenewCertificate"
                Title = "Renew expiring certificate"
                Description = "Renew or reissue certificates nearing expiration and update bound services."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ CertificateName = '$InputContext.MatchedItem.Thumbprint' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "New certificate is present and bound; expiration > 180 days."
            },
            @{
                AppliesToId = "PolicyAssignmentNonCompliant"
                RemediationActionId = "REM_ReapplyPolicyAssignment"
                Title = "Re-apply policy remediation"
                Description = "Trigger policy remediation task or rerun baselines for non-compliant assignments."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ PolicyName = '$InputContext.MatchedItem.PolicyName' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Policy reports Compliant after remediation task."
            },
            @{
                AppliesToId = "LowDiskSpaceSystemDrive"
                RemediationActionId = "REM_RunDiskCleanup"
                Title = "Run System Disk Cleanup (Elevated)"
                Description = "Initiates cleanmgr.exe with automated settings for system drive cleanup."
                ImplementationType = "Executable"
                TargetScriptPath = "cleanmgr.exe"
                Parameters = @{ Args = "/sagerun:1"}
                ConfirmationRequired = $true
                Impact = "Low"
                SuccessCriteria = "Disk space on C: increases measurably."
            },
            @{
                AppliesToId = "LowDiskSpaceSystemDrive"
                RemediationActionId = "REM_ClearTempFiles"
                Title = "Clear temporary files and package cache"
                Description = "Delete temp folders, old logs, and package caches contributing to low disk space."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ TargetDrive = 'C:' }
                ConfirmationRequired = $true
                Impact = "Low"
                SuccessCriteria = "System drive free space exceeds alert threshold."
            },
            @{
                AppliesToId = "DNSResolutionFailure"
                RemediationActionId = "REM_TestDNS"
                Title = "Test DNS resolution and switch to fallback resolver"
                Description = "Run nslookup/dig against primary and fallback resolvers; adjust DNS servers if primary fails."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ PrimaryResolver = '$InputContext.MatchedItem.DNSServer' }
                ConfirmationRequired = $true
                Impact = "Medium"
                SuccessCriteria = "Name resolution succeeds for required endpoints."
            },
            @{
                AppliesToId = "CPUSustainedHigh"
                RemediationActionId = "REM_CaptureTopProcesses"
                Title = "Capture top CPU consumers"
                Description = "Collect top processes/threads and assess runaway workloads before mitigation."
                ImplementationType = "Manual"
                TargetScriptPath = ""
                Parameters = @{ SampleSeconds = 60 }
                ConfirmationRequired = $true
                Impact = "Low"
                SuccessCriteria = "CPU pressure relieved or offending process identified."
            }
        )
        Write-ActivityLog "Loaded $($remediationRules.Count) hardcoded remediation rules."
    }

    $allSuggestedActions = [System.Collections.ArrayList]::new()

    # A rule is a hashtable (built-in) or a PSCustomObject (JSON), and may omit any field this function reads by name.
    # Under the module's Set-StrictMode -Version Latest a dot-read of a missing field throws, so each is read by name:
    # $null when absent, otherwise the stored value. The comma keeps a JSON array an array (a one-element array is not
    # unwrapped to its item), so the executor's type checks see what the rule holds.
    $ruleField = { param($r, $n) if ($r -is [System.Collections.IDictionary]) { if ($r.Contains($n)) { , $r[$n] } else { $null } } elseif ($r.PSObject.Properties[$n]) { , $r.PSObject.Properties[$n].Value } else { $null } }

    foreach ($item in $InputObject) {
        $lookupId = $null
        $inputContextForParameterResolution = $item # The whole item is the context

        if ($item -is [string]) {
            $lookupId = $item
        } else {
            # The first ID that is not null or blank counts: a suggested one (typically a RemediationActionId), that of
            # the top potential root cause, then the issue's.
            $rootCauseId = $null
            $rootCauses = & $ruleField $item 'PotentialRootCauses'
            if ($rootCauses -is [array] -and $rootCauses.Count -gt 0 -and $null -ne $rootCauses[0]) { $rootCauseId = & $ruleField $rootCauses[0] 'RootCauseRuleId' }
            foreach ($candidateId in (& $ruleField $item 'SuggestedRemediationId'), $rootCauseId, (& $ruleField $item 'MatchedIssueId'), (& $ruleField $item 'IssueId')) {
                if (-not [string]::IsNullOrWhiteSpace($candidateId)) { $lookupId = $candidateId; break }
            }
        }
        if ($null -eq $lookupId) { # null would match a rule that has no ID
            # The values can be raw event text, so only the type and the field names are logged. PSBase and BaseObject, because Keys and GetType can be a field.
            $fieldNames = if ($item -is [System.Collections.IDictionary]) { @($item.PSBase.Keys) } else { @($item.PSObject.Properties | ForEach-Object { $_.Name }) }
            Write-ActivityLog "Could not determine a suitable LookupID from an input item of type '$($item.PSObject.BaseObject.GetType().FullName)' with the fields: $(($fieldNames -join ', ') -replace '[\p{C}\p{Zl}\p{Zp}]', ' ')" -Level "WARNING"
            continue
        }

        $lookupIdForLog = "$lookupId" -replace '[\p{C}\p{Zl}\p{Zp}]', ' ' # an ID can be input text; the rules are compared with it as it is
        Write-ActivityLog "Processing input item with LookupID: '$lookupIdForLog'." -Level "DEBUG"

        $actionsForThisItem = [System.Collections.ArrayList]::new()
        $matchingRules = $remediationRules | Where-Object { (& $ruleField $_ 'AppliesToId') -eq $lookupId -or (& $ruleField $_ 'RemediationActionId') -eq $lookupId }


        foreach ($rule in $matchingRules) {
            if ($actionsForThisItem.Count -ge $MaxActionsPerInput) { break }

            Write-ActivityLog "Rule '$(& $ruleField $rule 'RemediationActionId')' matches LookupID '$lookupIdForLog'." -Level "DEBUG"
            $resolvedParameters = @{}
            $parameterBag = @{}
            $rawParams = & $ruleField $rule 'Parameters'
            if ($rawParams -is [hashtable]) {
                $parameterBag = $rawParams
            } elseif ($rawParams -is [psobject]) {
                foreach ($p in $rawParams.PSObject.Properties) { $parameterBag[$p.Name] = $p.Value }
            }

            foreach ($paramName in $parameterBag.PSBase.Keys) { # PSBase, because Keys can be a parameter
                $paramValueOrPath = $parameterBag[$paramName]
                if ($paramValueOrPath -is [string] -and $paramValueOrPath.StartsWith('$InputContext.')) {
                    try {
                        $resolvedParameters[$paramName] = Resolve-InputContextReference -InputContext $inputContextForParameterResolution -ReferencePath $paramValueOrPath
                        # The value can be raw event text, so it is not logged.
                        Write-ActivityLog "Resolved parameter '$paramName' from reference '$paramValueOrPath'." -Level "DEBUG"
                    } catch {
                        Write-ActivityLog "Failed to resolve parameter '$paramName' using reference '$paramValueOrPath'. Error: $($_.Exception.Message)" -Level "WARNING"
                        $resolvedParameters[$paramName] = $paramValueOrPath # Keep original path as value if resolution fails
                    }
                } else {
                    $resolvedParameters[$paramName] = $paramValueOrPath # Static value
                }
            }

            $confirmationRequired = & $ruleField $rule 'ConfirmationRequired'
            $action = [PSCustomObject]@{
                RemediationActionId = & $ruleField $rule 'RemediationActionId'
                Title = & $ruleField $rule 'Title'
                Description = & $ruleField $rule 'Description'
                ImplementationType = & $ruleField $rule 'ImplementationType'
                TargetScriptPath = & $ruleField $rule 'TargetScriptPath'
                TargetFunction = & $ruleField $rule 'TargetFunction'
                ResolvedParameters = $resolvedParameters
                ConfirmationRequired = if ($null -ne $confirmationRequired) { $confirmationRequired } else { $true }
                Impact = & $ruleField $rule 'Impact'
                SuccessCriteria = & $ruleField $rule 'SuccessCriteria'
                RollbackScript = & $ruleField $rule 'RollbackScript' # May need parameter resolution too
            }
            $actionsForThisItem.Add($action) | Out-Null
        }

        if ($actionsForThisItem.Count -gt 0) {
            # Sorting by Impact or a predefined priority could be added here if rules had such fields
            $allSuggestedActions.Add([PSCustomObject]@{
                InputContext = $item
                SuggestedActions = $actionsForThisItem # Already limited by MaxActionsPerInput if multiple rules matched one ID
                Timestamp = (Get-Date -Format o)
            }) | Out-Null
            Write-ActivityLog "Found $($actionsForThisItem.Count) actions for LookupID '$lookupIdForLog'."
        } else {
            Write-ActivityLog "No matching remediation rules found for LookupID '$lookupIdForLog'." -Level "INFO"
        }
    }

    Write-ActivityLog "Get-RemediationAction script finished. Generated action plans for $($allSuggestedActions.Count) input items."
    return $allSuggestedActions
}
