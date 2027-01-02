function Set-DataCollectionRules {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter(Mandatory)]
        [string]$WorkspaceId,
        [Parameter()]
        [ValidateSet('Security', 'Performance', 'Custom')]
        [string]$RuleType = 'Security',
        [Parameter()]
        [hashtable]$CustomConfig
    )

    begin {
        $dcrState = @{
            ServerName = $ServerName
            RuleType = $RuleType
            Status = "Starting"
            Timestamp = Get-Date
            Changes = @()
        }

        $defaultConfigs = $null
    }

    process {
        try {
            if (-not $defaultConfigs -and $RuleType -ne 'Custom') {
                # The templates ship in the module's config root, not the caller's working directory (AR-49).
                $templatePath = Join-Path $script:ConfigPath 'dcr-templates.json'
                $defaultConfigs = Get-Content -LiteralPath $templatePath -Encoding UTF8 -Raw -ErrorAction Stop | ConvertFrom-Json
            }

            # Select base configuration. The template file keeps each type under 'templates' (AR-49).
            $baseConfig = switch ($RuleType) {
                'Security' { $defaultConfigs.templates.security }
                'Performance' { $defaultConfigs.templates.performance }
                'Custom' { $CustomConfig }
            }

            # A rule needs a location, a resource group and data sources; no shipped template names
            # a location or a resource group. Refuse before any Azure call (AR-49).
            $missing = @('location', 'resourceGroup', 'dataSources' | Where-Object { -not (Test-DcrConfigField -Config $baseConfig -Name $_) })
            if ($missing.Count -gt 0) {
                throw "Data collection rule configuration for RuleType '$RuleType' is missing: $($missing -join ', ')."
            }

            # Create DCR
            $dcrParams = @{
                Name = "DCR-$ServerName-$RuleType"
                Location = $baseConfig.location
            }

            $dcrCommand = Get-Command New-AzDataCollectionRule -ErrorAction SilentlyContinue
            $dcrParameterNames = if ($dcrCommand) { @($dcrCommand.Parameters.Keys) } else { @() }

            if ($dcrParameterNames -contains 'ResourceGroupName') {
                $dcrParams.ResourceGroupName = $baseConfig.resourceGroup
            }
            else {
                $dcrParams.ResourceGroup = $baseConfig.resourceGroup
            }

            $dataSources = ConvertTo-HashtableSafe $baseConfig.dataSources
            $destinations = ConvertTo-HashtableSafe $baseConfig.destinations
            $streams = @($baseConfig.streams)

            if ($dcrParameterNames -contains 'DataSources') {
                $dcrParams.DataSources = $dataSources
            }
            else {
                if ($dataSources.ContainsKey('syslog')) {
                    $syslogSources = @(ConvertTo-ArraySafe $dataSources.syslog)
                    if ($syslogSources.Count -gt 0) {
                        $dcrParams.DataSourceSyslog = $syslogSources
                    }
                }

                if ($dataSources.ContainsKey('performanceCounters')) {
                    $performanceCounters = @(ConvertTo-ArraySafe $dataSources.performanceCounters)
                    if ($performanceCounters.Count -gt 0) {
                        $dcrParams.DataSourcePerformanceCounter = $performanceCounters
                    }
                }

                if ($dataSources.ContainsKey('windowsEventLogs')) {
                    $eventLogs = @(ConvertTo-ArraySafe $dataSources.windowsEventLogs)
                    if ($eventLogs.Count -gt 0) {
                        $dcrParams.DataSourceWindowsEventLog = $eventLogs
                    }
                }
            }

            $logAnalyticsDestinations = @(
                [PSCustomObject]@{
                    WorkspaceResourceId = $WorkspaceId
                    Name = 'LA-Destination'
                }
            )

            if ($dcrParameterNames -contains 'Destinations') {
                $dcrParams.Destinations = if ($destinations.Count -gt 0) {
                    $destinations
                }
                else {
                    @{ LogAnalytics = $logAnalyticsDestinations }
                }
            }
            elseif ($dcrParameterNames -contains 'DestinationLogAnalytic') {
                $dcrParams.DestinationLogAnalytic = $logAnalyticsDestinations
            }

            # @() keeps an empty result an empty array; a bare 'else { @() }' assigned $null (AR-112).
            $dataFlows = @(
                if ($streams.Count -gt 0) {
                    [PSCustomObject]@{
                        Streams = $streams
                        Destinations = @('LA-Destination')
                    }
                }
            )

            if ($dataFlows.Count -gt 0) {
                if ($dcrParameterNames -contains 'DataFlows') {
                    $dcrParams.DataFlows = $dataFlows
                }
                elseif ($dcrParameterNames -contains 'DataFlow') {
                    $dcrParams.DataFlow = $dataFlows
                }
            }

            if ($PSCmdlet.ShouldProcess($ServerName, "Create Data Collection Rule")) {
                $dcr = New-AzDataCollectionRule @dcrParams
                $dcrState.Changes += @{
                    Action = "Create"
                    RuleId = $dcr.Id
                    Timestamp = Get-Date
                }

                # Associate DCR with server
                $associationParams = @{
                    TargetResourceId = $ServerName
                    AssociationName = "DCR-Association-$RuleType"
                    RuleId = $dcr.Id
                }
                $association = New-AzDataCollectionRuleAssociation @associationParams
                $dcrState.Changes += @{
                    Action = "Associate"
                    AssociationId = $association.Id
                    Timestamp = Get-Date
                }

                # Validate DCR
                $validation = Test-DataCollectionRule -RuleId $dcr.Id
                if (-not $validation.Success) {
                    throw "DCR validation failed: $($validation.Error)"
                }

                $dcrState.Status = "Success"
            }
        }
        catch {
            $dcrState.Status = "Failed"
            $dcrState.Error = $_.Exception.Message
            Write-Warning "Failed to configure data collection rules: $($_.Exception.Message)"
        }
    }

    end {
        return [PSCustomObject]$dcrState
    }
}

function Test-DcrConfigField {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][object]$Config, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $Config) {
        return $false
    }

    if ($Config -is [System.Collections.IDictionary]) {
        if (-not $Config.Contains($Name)) {
            return $false
        }
        $value = $Config[$Name]
    }
    else {
        $property = $Config.PSObject.Properties[$Name]
        if ($null -eq $property) {
            return $false
        }
        $value = $property.Value
    }

    # Blank means a whitespace string only: an empty table or array of data sources is present.
    return -not ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)))
}

function ConvertTo-ArraySafe {
    [CmdletBinding()]
    param([Parameter()][object]$Value)

    if ($null -eq $Value) {
        return @()
    }

    if ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value)) {
        return @()
    }

    if ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string]) -and -not ($Value -is [System.Collections.IDictionary])) {
        return @($Value)
    }

    if ($Value.PSObject.Properties.Count -eq 0) {
        return @()
    }

    return @($Value)
}

function ConvertTo-HashtableSafe {
    [CmdletBinding()]
    param([Parameter()][object]$Value)

    if ($null -eq $Value) {
        return @{}
    }

    if ($Value -is [System.Collections.IDictionary]) {
        return @{} + $Value
    }

    $result = @{}
    foreach ($property in $Value.PSObject.Properties) {
        $result[$property.Name] = $property.Value
    }

    return $result
}