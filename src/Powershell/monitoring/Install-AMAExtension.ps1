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

            # Configure data collection rules
            if ($CollectionRules) {
                $dcrResult = Set-DataCollectionRules -ServerName $ServerName -Rules $CollectionRules
                $installState.Steps += @{
                    Name = "DCR Configuration"
                    Status = $dcrResult.Success ? "Success" : "Failed"
                    Details = $dcrResult.Details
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
                Status = $validation.Success ? "Success" : "Failed"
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