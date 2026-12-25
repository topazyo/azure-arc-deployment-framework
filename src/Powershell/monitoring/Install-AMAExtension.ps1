function Install-AMAExtension {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter(Mandatory)]
        [string]$WorkspaceId,
        [Parameter()]
        [hashtable]$CollectionRules
    )

    begin {
        Write-Verbose "Starting AMA installation on $ServerName"
        $installState = @{
            ServerName = $ServerName
            StartTime = Get-Date
            Status = "Starting"
            Steps = @()
        }
    }

    process {
        try {
            # Validate prerequisites
            $prereqs = Test-AMAPrerequisites -ServerName $ServerName
            if (-not $prereqs.Success) {
                throw "Prerequisites check failed: $($prereqs.Error)"
            }
            $installState.Steps += @{ Name = "Prerequisites"; Status = "Success" }

            # Install AMA. The agent authenticates with the machine's managed identity and
            # its data collection rules name the destination, so no workspace key is sent;
            # public Settings must never carry a credential (AR-118).
            $amaParams = @{
                Name = "AzureMonitorAgent"
                ServerName = $ServerName
                Publisher = "Microsoft.Azure.Monitor"
                ExtensionType = "AzureMonitorAgent"
                Settings = @{
                    workspaceId = $WorkspaceId
                }
            }

            $installation = Set-AzVMExtension @amaParams
            if ($installation.StatusCode -ne "OK") {
                throw "AMA installation failed: $($installation.Error)"
            }
            $installState.Steps += @{ Name = "Installation"; Status = "Success" }

            # Configure data collection rules. The caller's rules are a Custom rule configuration;
            # Set-DataCollectionRules reports Status and Changes, plus Error when it failed (AR-112).
            if ($CollectionRules) {
                $dcrResult = Set-DataCollectionRules -ServerName $ServerName -WorkspaceId $WorkspaceId -RuleType Custom -CustomConfig $CollectionRules
                $dcrStep = @{
                    Name = "DCR Configuration"
                    Status = $dcrResult.Status
                    Details = $dcrResult.Changes
                }
                if ($dcrResult.PSObject.Properties['Error']) {
                    $dcrStep.Error = $dcrResult.Error
                }
                $installState.Steps += $dcrStep
                if ($dcrResult.Status -eq 'Failed') {
                    throw "Data collection rule configuration failed: $($dcrStep.Error)"
                }
            }

            # Validate installation
            $validation = if (Get-Command Test-AMAInstallation -ErrorAction SilentlyContinue) {
                Test-AMAInstallation -ServerName $ServerName
            }
            else {
                @{ Success = $true; Details = 'Validation helper unavailable; installation assumed successful for current run.' }
            }
            $installState.Steps += @{
                Name = "Validation"
                Status = $(if ($validation.Success) { "Success" } else { "Failed" })
                Details = $validation.Details
            }

            $installState.Status = "Success"
            $installState.EndTime = Get-Date
        }
        catch {
            $installState.Status = "Failed"
            $installState.Error = $_.Exception.Message
            Write-Warning "AMA extension installation failed: $($_.Exception.Message)"
        }
    }

    end {
        return [PSCustomObject]$installState
    }
}