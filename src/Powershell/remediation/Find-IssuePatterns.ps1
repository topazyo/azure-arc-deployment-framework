# Find-IssuePatterns.ps1
# This script finds defined issue patterns in structured input data.
# TODO: Enhance operator set (e.g., date comparisons, list operations).
# TODO: Refine MaxIssuesToFind logic for distinct IssueIds if needed.

Function Find-IssuePatterns {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory=$true)]
        [object[]]$InputData,

        [Parameter(Mandatory=$false)]
        [string]$IssuePatternDefinitionsPath,

        [Parameter(Mandatory=$false)]
        [int]$MaxIssuesToFind = 0, # 0 means all

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\FindIssuePatterns_Activity.log"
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

    Write-ActivityLog "Starting Find-IssuePatterns script. InputData count: $($InputData.Count). MaxIssuesToFind: $MaxIssuesToFind."

    $issuePatterns = @()

    if (-not [string]::IsNullOrWhiteSpace($IssuePatternDefinitionsPath)) {
        Write-ActivityLog "Loading issue pattern definitions from: $IssuePatternDefinitionsPath"
        if (Test-Path $IssuePatternDefinitionsPath -PathType Leaf) {
            try {
                $jsonContent = Get-Content -Path $IssuePatternDefinitionsPath -Encoding UTF8 -Raw | ConvertFrom-Json -ErrorAction Stop
                if ($jsonContent.issuePatterns) {
                    $issuePatterns = $jsonContent.issuePatterns
                    Write-ActivityLog "Successfully loaded $($issuePatterns.Count) issue patterns from JSON file."
                } else {
                    Write-ActivityLog "Pattern file '$IssuePatternDefinitionsPath' does not contain an 'issuePatterns' array at the root." -Level "WARNING"
                }
            } catch {
                Write-ActivityLog "Failed to load or parse issue pattern file '$IssuePatternDefinitionsPath'. Error: $($_.Exception.Message)" -Level "ERROR"
            }
        } else {
            Write-ActivityLog "Issue pattern definitions file not found at: $IssuePatternDefinitionsPath" -Level "WARNING"
        }
    }

    if ($issuePatterns.Count -eq 0) {
        Write-ActivityLog "Using hardcoded issue pattern definitions."
        $issuePatterns = @(
            @{
                IssueId = "ServiceCrashUnexpected"
                Description = "A service terminated unexpectedly."
                DataSignatures = @(
                    @{ Property = "EventId"; Operator = "Equals"; Value = 7034 },
                    @{ Property = "Message"; Operator = "Contains"; Value = "terminated unexpectedly" }
                )
                Severity = "High"
                SuggestedRemediationId = "REM_RestartService_Generic"
            },
            @{
                IssueId = "ServiceRestartLoop"
                Description = "Service is repeatedly terminating and restarting."
                DataSignatures = @(
                    @{ Property = "EventId"; Operator = "Equals"; Value = 7031 },
                    @{ Property = "Message"; Operator = "Contains"; Value = "terminated unexpectedly" },
                    @{ Property = "Message"; Operator = "Contains"; Value = "restart" }
                )
                Severity = "High"
                SuggestedRemediationId = "REM_CheckServiceRecoveryOptions"
            },
            @{
                IssueId = "ExtensionInstallFailure"
                Description = "Arc/guest extension installation failed."
                DataSignatures = @(
                    @{ Property = "Source"; Operator = "Contains"; Value = "Extension" },
                    @{ Property = "Message"; Operator = "Contains"; Value = "failed" },
                    @{ Property = "Message"; Operator = "Contains"; Value = "install" }
                )
                Severity = "High"
                SuggestedRemediationId = "REM_RetryExtensionDeployment"
            },
            @{
                IssueId = "ArcAgentDisconnected"
                Description = "Arc agent (himds/guest agent) lost connectivity or heartbeat."
                DataSignatures = @(
                    @{ Property = "Source"; Operator = "Contains"; Value = "AzureConnectedMachineAgent" },
                    @{ Property = "Message"; Operator = "Contains"; Value = "disconnected" }
                )
                Severity = "High"
                SuggestedRemediationId = "REM_RestartArcAgent"
            },
            @{
                IssueId = "CertificateExpiringSoon"
                Description = "A certificate used by the node is nearing expiration."
                DataSignatures = @(
                    @{ Property = "DaysToExpiry"; Operator = "LessThanOrEqual"; Value = 30 }
                )
                Severity = "Medium"
                SuggestedRemediationId = "REM_RenewCertificate"
            },
            @{
                IssueId = "PolicyAssignmentNonCompliant"
                Description = "Resource is non-compliant with an assigned policy."
                DataSignatures = @(
                    @{ Property = "Message"; Operator = "Contains"; Value = "non-compliant" },
                    @{ Property = "Message"; Operator = "Contains"; Value = "policy" }
                )
                Severity = "Medium"
                SuggestedRemediationId = "REM_ReapplyPolicyAssignment"
            },
            @{
                IssueId = "LowDiskSpaceSystemDrive"
                Description = "The system drive (C:) is reported as low on disk space."
                DataSignatures = @(
                    @{ Property = "EventId"; Operator = "Equals"; Value = 2013 },
                    @{ Property = "Source"; Operator = "Equals"; Value = "srv" },
                    @{ Property = "Message"; Operator = "MatchesRegex"; Value = "The C: disk is at or near capacity" }
                )
                Severity = "Medium"
                SuggestedRemediationId = "REM_RunDiskCleanup"
            },
            @{
                IssueId = "DNSResolutionFailure"
                Description = "DNS client failed to resolve a name."
                DataSignatures = @(
                    @{ Property = "EventId"; Operator = "Equals"; Value = 1014 },
                    @{ Property = "Source"; Operator = "Equals"; Value = "Microsoft-Windows-DNS-Client" }
                )
                Severity = "Medium"
                SuggestedRemediationId = "REM_TestDNS"
            },
            @{
                IssueId = "CPUSustainedHigh"
                Description = "CPU usage sustained above threshold for multiple minutes."
                DataSignatures = @(
                    @{ Property = "CpuPercentage"; Operator = "GreaterThanOrEqual"; Value = 85 },
                    @{ Property = "DurationSeconds"; Operator = "GreaterThanOrEqual"; Value = 300 }
                )
                Severity = "Medium"
                SuggestedRemediationId = "REM_CaptureTopProcesses"
            }
        )
        Write-ActivityLog "Loaded $($issuePatterns.Count) hardcoded issue patterns."
    }

    $foundIssues = [System.Collections.ArrayList]::new()

    # A pattern is a hashtable (built-in) or a PSCustomObject (JSON) and may omit Description, Severity and
    # SuggestedRemediationId. Under the module's Set-StrictMode -Version Latest a dot-read of a missing field throws, so
    # these are read by name: $null when absent, otherwise the stored value (the comma keeps an array an array).
    $patternField = { param($p, $n) if ($p -is [System.Collections.IDictionary]) { if ($p.Contains($n)) { , $p[$n] } else { $null } } elseif ($p.PSObject.Properties[$n]) { , $p.PSObject.Properties[$n].Value } else { $null } }

    foreach ($item in $InputData) {
        if ($MaxIssuesToFind -gt 0 -and $foundIssues.Count -ge $MaxIssuesToFind) {
            Write-ActivityLog "Reached MaxIssuesToFind ($MaxIssuesToFind). Stopping further processing of input items."
            break
        }

        Write-ActivityLog "Processing input item: $($item | Out-String -Width 200)" -Level "DEBUG"

        foreach ($pattern in $issuePatterns) {
            $allSignaturesMatch = $true # Assume match until a signature fails
            if (-not $pattern.DataSignatures -or $pattern.DataSignatures.Count -eq 0) {
                Write-ActivityLog "Pattern '$($pattern.IssueId)' has no DataSignatures defined. Skipping." -Level "WARNING"
                $allSignaturesMatch = $false
            }

            foreach ($signature in $pattern.DataSignatures) {
                if (-not ($item.PSObject.Properties[$signature.Property])) {
                    Write-ActivityLog "Input item does not have property '$($signature.Property)' required by pattern '$($pattern.IssueId)'. Signature does not match." -Level "DEBUG"
                    $allSignaturesMatch = $false
                    break
                }

                $itemValue = $item.$($signature.Property)
                $conditionValue = $signature.Value
                $operator = $signature.Operator

                $signatureMatched = $false
                # The number operators accept [decimal] because Windows PowerShell 5.1 reads a JSON fraction as one.
                switch ($operator) {
                    "Equals"             { $signatureMatched = ($itemValue -eq $conditionValue) }
                    "NotEquals"          { $signatureMatched = ($itemValue -ne $conditionValue) }
                    "Contains"           {
                        if ($itemValue -is [string]) { $signatureMatched = ($itemValue -match [regex]::Escape($conditionValue)) }
                        else { Write-ActivityLog "Operator 'Contains' used on non-string property '$($signature.Property)' for pattern '$($pattern.IssueId)'." -Level "DEBUG"; $signatureMatched = $false }
                    }
                    "StartsWith"         {
                        if ($itemValue -is [string]) { $signatureMatched = $itemValue.StartsWith($conditionValue, $true, [System.Globalization.CultureInfo]::InvariantCulture) }
                        else { Write-ActivityLog "Operator 'StartsWith' used on non-string property '$($signature.Property)' for pattern '$($pattern.IssueId)'." -Level "DEBUG"; $signatureMatched = $false }
                    }
                    "EndsWith"           {
                        if ($itemValue -is [string]) { $signatureMatched = $itemValue.EndsWith($conditionValue, $true, [System.Globalization.CultureInfo]::InvariantCulture) }
                        else { Write-ActivityLog "Operator 'EndsWith' used on non-string property '$($signature.Property)' for pattern '$($pattern.IssueId)'." -Level "DEBUG"; $signatureMatched = $false }
                    }
                    "GreaterThan"        {
                        if (($itemValue -is [int] -or $itemValue -is [double] -or $itemValue -is [long] -or $itemValue -is [decimal]) -and `
                            ($conditionValue -is [int] -or $conditionValue -is [double] -or $conditionValue -is [long] -or $conditionValue -is [decimal])) {
                                $signatureMatched = ($itemValue -gt $conditionValue)
                        } else { $signatureMatched = $false }
                    }
                    "GreaterThanOrEqual" {
                        if (($itemValue -is [int] -or $itemValue -is [double] -or $itemValue -is [long] -or $itemValue -is [decimal]) -and `
                            ($conditionValue -is [int] -or $conditionValue -is [double] -or $conditionValue -is [long] -or $conditionValue -is [decimal])) {
                                $signatureMatched = ($itemValue -ge $conditionValue)
                        } else { $signatureMatched = $false }
                    }
                    "LessThan"           {
                        if (($itemValue -is [int] -or $itemValue -is [double] -or $itemValue -is [long] -or $itemValue -is [decimal]) -and `
                            ($conditionValue -is [int] -or $conditionValue -is [double] -or $conditionValue -is [long] -or $conditionValue -is [decimal])) {
                                $signatureMatched = ($itemValue -lt $conditionValue)
                        } else { $signatureMatched = $false }
                    }
                    "LessThanOrEqual"    {
                        if (($itemValue -is [int] -or $itemValue -is [double] -or $itemValue -is [long] -or $itemValue -is [decimal]) -and `
                            ($conditionValue -is [int] -or $conditionValue -is [double] -or $conditionValue -is [long] -or $conditionValue -is [decimal])) {
                                $signatureMatched = ($itemValue -le $conditionValue)
                        } else { $signatureMatched = $false }
                    }
                    "MatchesRegex"       {
                        if ($itemValue -is [string]) { $signatureMatched = ($itemValue -match $conditionValue) }
                        else { Write-ActivityLog "Operator 'MatchesRegex' used on non-string property '$($signature.Property)' for pattern '$($pattern.IssueId)'." -Level "DEBUG"; $signatureMatched = $false }
                    }
                    default {
                        Write-ActivityLog "Unsupported operator '$operator' in pattern '$($pattern.IssueId)' for property '$($signature.Property)'." -Level "WARNING"
                        $signatureMatched = $false
                    }
                }

                if (-not $signatureMatched) {
                    $allSignaturesMatch = $false
                    Write-ActivityLog "Signature did not match for pattern '$($pattern.IssueId)': Prop='$($signature.Property)', Op='$operator', Val='$conditionValue', ItemVal='$itemValue'." -Level "DEBUG"
                    break
                }
            } # End foreach signature

            if ($allSignaturesMatch) {
                Write-ActivityLog "Item matched all signatures for pattern '$($pattern.IssueId)' (Description: $(& $patternField $pattern 'Description'))." -Level "INFO"
                $foundIssues.Add([PSCustomObject]@{
                    MatchedIssueId          = $pattern.IssueId
                    MatchedIssueDescription = & $patternField $pattern 'Description'
                    MatchedItem             = $item
                    PatternSeverity         = & $patternField $pattern 'Severity'
                    SuggestedRemediationId  = & $patternField $pattern 'SuggestedRemediationId'
                    Timestamp               = (Get-Date -Format o)
                }) | Out-Null

                # If MaxIssuesToFind is about distinct IssueIDs, logic would be more complex here.
                # Current simple interpretation: stop if total found issues (items) reach the max.
                if ($MaxIssuesToFind -gt 0 -and $foundIssues.Count -ge $MaxIssuesToFind) {
                    Write-ActivityLog "Reached MaxIssuesToFind ($MaxIssuesToFind) based on total matched items. Halting search for this item." -Level "DEBUG"
                    break # Stop checking more patterns for this item
                }
            }
        } # End foreach pattern

        if ($MaxIssuesToFind -gt 0 -and $foundIssues.Count -ge $MaxIssuesToFind) {
            Write-ActivityLog "Total matched items reached MaxIssuesToFind ($MaxIssuesToFind). Further input items will be skipped."
            break # Stop processing further input items
        }
    } # End foreach item

    Write-ActivityLog "Find-IssuePatterns script finished. Found $($foundIssues.Count) matching issue instances."
    return $foundIssues
}
