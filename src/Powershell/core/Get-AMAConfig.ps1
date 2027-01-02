<#
.SYNOPSIS
Retrieves Azure Monitor Agent configuration and collection status.

.DESCRIPTION
Collects AMA service state, configuration files, workspace binding, data
collection rule metadata, and optional registry, version, Azure association,
and log-collection details for a target server. Unless -IncludeSecrets is
passed, every value whose name matches ConvertTo-RedactedArcConfig's
secret-name test is replaced with '*** REDACTED ***' at any depth in the
returned settings, agent and monitoring files, the DCR data sources included.
URLs and proxy values in them are redacted by that function too. The error events of
-Detailed hold no message text without it.

.PARAMETER ServerName
Target server to inspect.

.PARAMETER Detailed
Includes registry, version, Azure DCR association, and log collection details.

.PARAMETER IncludeSecrets
Returns the AMA configuration files without redaction and, with -Detailed, the
message text of the error events. No in-module caller passes it; never log its output.

.OUTPUTS
PSCustomObject
#>
function Get-AMAConfig {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [switch]$Detailed,
        [Parameter()]
        [switch]$IncludeSecrets
    )

    begin {
        $configResult = @{
            ServerName = $ServerName
            Timestamp = Get-Date
            ConfigFound = $false
            ConfigDetails = @{}
            WorkspaceId = $null
            DCRs = @()
        }

        Write-Verbose "Retrieving AMA configuration for $ServerName"
        Write-Log -Message "Retrieving AMA configuration for $ServerName" -Level Information
    }

    process {
        try {
            # Check if AMA service exists on the target (AR-59). A query that fails throws to the
            # catch below and is reported as an Error, not as an absent service.
            $service = Get-RemoteServiceStatus -ServerName $ServerName -Name 'AzureMonitorAgent'
            if (-not $service) {
                Write-Verbose "AMA service not found on $ServerName"
                Write-Log -Message "AMA service not found on $ServerName" -Level Warning
                $configResult.Error = "AMA service not installed"
                return  # the end block emits the one result
            }

            $configResult.ServiceStatus = $service.Status
            $configResult.ServiceStartType = $service.StartType

            # Get AMA configuration files
            $readConfigFiles = {
                $configPath = "C:\Program Files\Azure Monitor Agent\config"
                if (Test-Path $configPath) {
                    $files = @{
                        SettingsJson = if (Test-Path "$configPath\settings.json") {
                            Get-Content "$configPath\settings.json" -Encoding UTF8 -Raw | ConvertFrom-Json
                        } else { $null }

                        AgentJson = if (Test-Path "$configPath\agent.json") {
                            Get-Content "$configPath\agent.json" -Encoding UTF8 -Raw | ConvertFrom-Json
                        } else { $null }

                        MonitoringConfigJson = if (Test-Path "$configPath\monitoring_config.json") {
                            Get-Content "$configPath\monitoring_config.json" -Encoding UTF8 -Raw | ConvertFrom-Json
                        } else { $null }
                    }
                    return $files
                }
                return $null
            }
            # A remote failure stops here instead of reaching the caller's error stream, and is
            # reported without its message. The script block runs on the target's default
            # remoting endpoint, Microsoft.PowerShell, which is Windows PowerShell (5.1 on
            # current Windows Server); its ConvertFrom-Json error quotes the malformed file text
            # ("Invalid JSON primitive: <token>"), and Error is written to the diagnostics report.
            try {
                $configFiles = Invoke-Command -ComputerName $ServerName -ScriptBlock $readConfigFiles -ErrorAction Stop
            }
            catch {
                throw "AMA configuration files could not be read on ${ServerName}: $($_.CategoryInfo.Category) ($($_.CategoryInfo.Reason))"
            }

            if (-not $configFiles) {
                Write-Verbose "AMA configuration files not found on $ServerName"
                Write-Log -Message "AMA configuration files not found on $ServerName" -Level Warning
                $configResult.Error = "Configuration files not found"
                return  # the end block emits the one result
            }

            $configResult.ConfigFound = $true

            # Redact every returned file before any of its properties is read: under the module's
            # StrictMode a read can throw, and the catch below must then find no unredacted content
            # in the result. ConvertTo-RedactedArcConfig (Get-ArcAgentConfig.ps1) replaces each
            # secret-named value at any depth. config.json is not read: nothing returns it.
            $amaFiles = @{}
            foreach ($fileKey in 'SettingsJson', 'AgentJson', 'MonitoringConfigJson') {
                $amaFiles[$fileKey] = if ($IncludeSecrets) {
                    $configFiles[$fileKey]
                }
                else {
                    ConvertTo-RedactedArcConfig -InputObject $configFiles[$fileKey]
                }
            }

            # Extract workspace information
            $settings = $amaFiles['SettingsJson']
            if ($settings) {
                $configResult.ConfigDetails.Settings = $settings

                # Extract workspace ID. A dot-read of an absent workspaceId throws under StrictMode.
                $workspaceIdProperty = $settings.PSObject.Properties['workspaceId']
                if ($workspaceIdProperty -and $workspaceIdProperty.Value) {
                    $configResult.WorkspaceId = $workspaceIdProperty.Value
                }
            }

            # Extract agent configuration
            if ($amaFiles['AgentJson']) {
                $configResult.ConfigDetails.Agent = $amaFiles['AgentJson']
            }

            # Extract monitoring configuration
            $monitoringConfig = $amaFiles['MonitoringConfigJson']
            if ($monitoringConfig) {
                $configResult.ConfigDetails.MonitoringConfig = $monitoringConfig

                # Extract DCR information
                if ($monitoringConfig.dataCollectionRules) {
                    foreach ($dcr in $monitoringConfig.dataCollectionRules) {
                        $configResult.DCRs += @{
                            Id = $dcr.id
                            Name = $dcr.name
                            Streams = $dcr.streams
                            DataSources = $dcr.dataSources
                        }
                    }
                }
            }

            # Get additional details if requested
            if ($Detailed) {
                # Get registry configuration
                $registryConfig = Invoke-Command -ComputerName $ServerName -ScriptBlock {
                    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\AzureMonitorAgent"
                    if (Test-Path $regPath) {
                        $regValues = Get-ItemProperty -Path $regPath
                        return $regValues
                    }
                    return $null
                }

                if ($registryConfig) {
                    $configResult.ConfigDetails.Registry = @{
                        DisplayName = $registryConfig.DisplayName
                        ImagePath = $registryConfig.ImagePath
                        Start = $registryConfig.Start
                        Type = $registryConfig.Type
                    }
                }

                # Get installed version
                $versionInfo = Invoke-Command -ComputerName $ServerName -ScriptBlock {
                    $amaPath = "C:\Program Files\Azure Monitor Agent\Agent\AzureMonitorAgent.exe"
                    if (Test-Path $amaPath) {
                        $fileVersion = (Get-Item $amaPath).VersionInfo.FileVersion
                        $productVersion = (Get-Item $amaPath).VersionInfo.ProductVersion
                        return @{
                            FileVersion = $fileVersion
                            ProductVersion = $productVersion
                        }
                    }
                    return $null
                }

                if ($versionInfo) {
                    $configResult.Version = $versionInfo.ProductVersion
                    $configResult.FileVersion = $versionInfo.FileVersion
                }

                # Get DCR associations from Azure
                try {
                    $arcServer = Get-AzConnectedMachine -Name $ServerName -ErrorAction SilentlyContinue
                    if ($arcServer) {
                        $dcrAssociations = Get-AzDataCollectionRuleAssociation -TargetResourceId $arcServer.Id
                        $configResult.AzureDCRAssociations = $dcrAssociations | ForEach-Object {
                            @{
                                Name = $_.Name
                                RuleId = $_.DataCollectionRuleId
                            }
                        }
                    }
                }
                catch {
                    Write-Verbose "Could not retrieve DCR associations from Azure: $_"
                    Write-Log -Message "Could not retrieve DCR associations from Azure: $_" -Level Warning
                }

                # Get log collection status
                $logCollectionStatus = Get-AMALogCollectionStatus -ServerName $ServerName -IncludeSecrets:$IncludeSecrets
                if ($logCollectionStatus) {
                    $configResult.LogCollection = $logCollectionStatus
                }
            }
        }
        catch {
            $configResult.Error = $_.Exception.Message
            Write-Verbose "Failed to retrieve AMA configuration: $($_.Exception.Message)"
            Write-Log -Message "Failed to retrieve AMA configuration: $_" -Level Error
        }
    }

    end {
        return [PSCustomObject]$configResult
    }
}

<#
.SYNOPSIS
Summarizes AMA log volume, recent errors, and buffer usage.

.PARAMETER ServerName
Target server to inspect.

.PARAMETER IncludeSecrets
Adds the message text of the error events, which can quote configuration values.
Without it the text stays on the target.
#>
function Get-AMALogCollectionStatus {
    [CmdletBinding()]
    param (
        [string]$ServerName,
        [switch]$IncludeSecrets
    )

    try {
        $logStatus = Invoke-Command -ComputerName $ServerName -ArgumentList $IncludeSecrets.IsPresent -ScriptBlock {
            param ([bool]$IncludeMessage)

            # Check log directories
            $logPath = "C:\Program Files\Azure Monitor Agent\Logs"
            $logFiles = if (Test-Path $logPath) { Get-ChildItem $logPath -Recurse -File } else { @() }

            # Check event logs
            $amaEvents = Get-WinEvent -LogName "Microsoft-Azure-Monitor-Agent/Operational" -MaxEvents 100 -ErrorAction SilentlyContinue
            $errorEvents = $amaEvents | Where-Object { $_.LevelDisplayName -eq "Error" }
            $warningEvents = $amaEvents | Where-Object { $_.LevelDisplayName -eq "Warning" }

            # Check buffer files
            $bufferPath = "C:\Program Files\Azure Monitor Agent\Agent\Buffer"
            $bufferFiles = if (Test-Path $bufferPath) { Get-ChildItem $bufferPath -Recurse -File } else { @() }
            $bufferSize = ($bufferFiles | Measure-Object -Property Length -Sum).Sum

            return @{
                LogCount = $logFiles.Count
                LogSize = ($logFiles | Measure-Object -Property Length -Sum).Sum
                RecentErrorCount = $errorEvents.Count
                RecentWarningCount = $warningEvents.Count
                BufferFileCount = $bufferFiles.Count
                BufferSize = $bufferSize
                RecentErrors = $errorEvents | Select-Object -First 5 | ForEach-Object {
                    $recentError = @{
                        TimeCreated = $_.TimeCreated
                        Id = $_.Id
                    }
                    if ($IncludeMessage) { $recentError.Message = $_.Message }
                    $recentError
                }
            }
        }

        return $logStatus
    }
    catch {
        Write-Verbose "Failed to retrieve log collection status: $_"
        return $null
    }
}