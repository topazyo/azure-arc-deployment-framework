<#
.SYNOPSIS
Collects Arc and optional AMA diagnostics for a target server.

.DESCRIPTION
Builds a diagnostics bundle containing system state, Arc status, AMA status,
connectivity data, logs, and optional detailed-analysis sections, then writes the
result to the requested output location.

.PARAMETER ServerName
Target server to diagnose.

.PARAMETER WorkspaceId
Optional workspace identifier used for AMA-related diagnostics.

.PARAMETER DetailedScan
Includes additional detailed-analysis sections in the diagnostics bundle.

.PARAMETER OutputPath
Directory used for diagnostics output artifacts.

.OUTPUTS
PSCustomObject

.EXAMPLE
Start-ArcDiagnostics -ServerName 'SERVER01' -WorkspaceId '<workspace-id>' -DetailedScan -OutputPath '.\Diagnostics'
#>
function Start-ArcDiagnostics {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [string]$WorkspaceId,
        [Parameter()]
        [switch]$DetailedScan,
        [Parameter()]
        [string]$OutputPath = ".\Diagnostics"
    )

    begin {
        $useTestData = $env:ARC_DIAG_TESTDATA -eq '1'

        # Ensure logging path exists for Write-Log consumers; default to OutputPath if not preset
        $existingLogPath = $null
        try { $existingLogPath = Get-Variable -Name AzureArcFramework_LogPath -Scope Global -ValueOnly -ErrorAction Stop } catch { Write-Verbose 'Global log path is not preset; defaulting to the diagnostics output path.' }

        if (-not $existingLogPath) {
            # Resolve-Path returns nothing for a directory that does not exist yet (a
            # non-terminating error), and Join-Path then throws on $null. This resolves the
            # path without requiring it to exist.
            $resolvedOutput = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputPath)

            $global:AzureArcFramework_LogPath = Join-Path $resolvedOutput 'ArcDiagnostics.log'
        } else {
            $global:AzureArcFramework_LogPath = $existingLogPath
        }

        $diagnosticResults = @{
            Timestamp = Get-Date
            ServerName = $ServerName
            SystemState = @{}
            ArcStatus = @{}
            AMAStatus = @{}
            Connectivity = @{}
            Logs = @{}
            DetailedAnalysis = @{}
        }

        # Ensure output directory exists

        function Get-ArcHeartbeatSnapshot {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory)]
                [string]$ServerName
            )

            if (Get-Command Get-LastHeartbeat -ErrorAction SilentlyContinue) {
                return Get-LastHeartbeat -ServerName $ServerName
            }

            $heartbeatScriptPath = Join-Path $PSScriptRoot 'Get-LastHeartbeat.ps1'
            if (Test-Path $heartbeatScriptPath -PathType Leaf) {
                . $heartbeatScriptPath
                if (Get-Command Get-LastHeartbeat -ErrorAction SilentlyContinue) {
                    return Get-LastHeartbeat -ServerName $ServerName
                }
            }

            return $null
        }

        # Runs one collector. A failure becomes that item's status instead of ending the
        # whole collection (AR-11): NotImplemented for the module's placeholder commands,
        # which throw '<name> is not implemented.', and Error for anything else.
        function Invoke-DiagnosticCollector {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory)]
                [string]$Name,
                [Parameter(Mandatory)]
                [scriptblock]$Collector
            )

            try {
                & $Collector
            }
            catch {
                $message = $_.Exception.Message
                $status = if ($message -match 'is not implemented\.') { 'NotImplemented' } else { 'Error' }
                $level = if ($status -eq 'Error') { 'Error' } else { 'Warning' }
                try {
                    Write-Log -Message "Diagnostic section $Name failed: $message" -Level $level -Component 'Start-ArcDiagnostics'
                } catch { Write-Warning "Failed to write the $Name failure to the framework log: $($_.Exception.Message)" }
                @{ Status = $status; Message = $message }
            }
        }

        # One service's state, read null-safely: Get-Service returns nothing for an absent
        # service, and the module runs under StrictMode, where reading a property of $null
        # or a missing property throws (AR-11).
        function Get-DiagnosticServiceState {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory)]
                [string]$Name,
                [Parameter(Mandatory)]
                [string]$ServerName
            )

            $getServiceParams = @{ Name = $Name; ErrorAction = 'SilentlyContinue' }
            if ((Get-Command Get-Service).Parameters.ContainsKey('ComputerName')) {
                $getServiceParams.ComputerName = $ServerName
            }
            elseif (@($env:COMPUTERNAME, 'localhost', '.') -notcontains $ServerName) {
                # PowerShell 7's Get-Service has no -ComputerName: without it this would read the
                # LOCAL machine's service and report it as the target's.
                return @{
                    Status = 'NotSupported'
                    Message = "Get-Service cannot query a remote computer in this PowerShell; the $Name service on $ServerName was not read."
                }
            }
            $service = Get-Service @getServiceParams | Select-Object -First 1
            if ($null -eq $service) {
                return @{ ServiceStatus = $null; StartType = $null; Dependencies = @() }
            }

            $dependentServices = $service.PSObject.Properties['DependentServices']
            return @{
                ServiceStatus = $service.Status
                StartType = $service.StartType
                Dependencies = @(if ($null -ne $dependentServices) { $dependentServices.Value })
            }
        }

        if (-not (Test-Path $OutputPath)) {
            New-Item -Path $OutputPath -ItemType Directory -Force | Out-Null
        }

        Write-Verbose "Starting diagnostic collection for $ServerName"
    }

    process {
        try {
            try {
                Write-Log -Level Information -Message "Starting diagnostic collection for $ServerName"
            } catch { Write-Warning "Failed to write the diagnostics start to the framework log: $($_.Exception.Message)" }
            if ($useTestData) {
                $diagnosticResults.SystemState = @{
                    OS = @{ Version = '10.0.17763'; BuildNumber = '17763' }
                    Hardware = @{ CPU = @{ LoadPercentage = 10 }; Memory = @{ AvailableGB = 16 } }
                }

                $diagnosticResults.ArcStatus = @{
                    ServiceStatus = 'Running'
                    StartType = 'Automatic'
                    Dependencies = @()
                    Configuration = @{ Version = '1.0' }
                    LastHeartbeat = (Get-Date).AddMinutes(-5)
                }

                if ($WorkspaceId) {
                    $diagnosticResults.AMAStatus = @{
                        ServiceStatus = 'Running'
                        StartType = 'Automatic'
                        Configuration = @{ WorkspaceId = $WorkspaceId }
                        DataCollection = @{ Status = 'Active'; LastHeartbeat = Get-Date }
                        DCRStatus = @{ State = 'Enabled' }
                    }
                }

                $diagnosticResults.Connectivity = @{
                    Arc = @{ Success = $true }
                    AMA = if ($WorkspaceId) { @{ Success = $true } }
                    Proxy = @{ ProxyServer = $null; ProxyPort = $null }
                    NetworkPaths = @()
                }

                $diagnosticResults.Logs = @{
                    Arc = @('Arc log 1')
                    AMA = if ($WorkspaceId) { @('AMA log 1') }
                    System = @('System log 1')
                    Security = @('Security log 1')
                }

                if ($DetailedScan) {
                    $diagnosticResults.DetailedAnalysis = @{
                        CertificateChain = @{ Valid = $true }
                        ProxyConfiguration = @{}
                        FirewallRules = @{}
                        PerformanceMetrics = @{}
                        SecurityBaseline = @{ Status = 'Pass' }
                    }
                }

                Write-Output ([PSCustomObject]$diagnosticResults)
                return
            }
            # Each collector runs through Invoke-DiagnosticCollector, so one failing item is
            # recorded as @{ Status; Message } and the remaining sections still run (AR-11).

            # System State Collection
            $diagnosticResults.SystemState = Invoke-DiagnosticCollector -Name 'SystemState' -Collector { Get-SystemState -ServerName $ServerName }
            Write-Progress -Activity "Arc Diagnostics" -Status "Collecting System State" -PercentComplete 20

            # Arc Agent Status. The service query is the section's own collector: when it
            # fails, ArcStatus holds its Status and Message beside the other items.
            $arcStatus = Invoke-DiagnosticCollector -Name 'ArcStatus' -Collector { Get-DiagnosticServiceState -Name 'himds' -ServerName $ServerName }
            $arcStatus['Configuration'] = Invoke-DiagnosticCollector -Name 'ArcStatus.Configuration' -Collector { Get-ArcAgentConfig -ServerName $ServerName }
            $arcStatus['LastHeartbeat'] = Invoke-DiagnosticCollector -Name 'ArcStatus.LastHeartbeat' -Collector { Get-ArcHeartbeatSnapshot -ServerName $ServerName }
            $diagnosticResults.ArcStatus = $arcStatus
            Write-Progress -Activity "Arc Diagnostics" -Status "Checking Arc Status" -PercentComplete 40

            # AMA Status (if workspace provided)
            if ($WorkspaceId) {
                $amaStatus = Invoke-DiagnosticCollector -Name 'AMAStatus' -Collector { Get-DiagnosticServiceState -Name 'AzureMonitorAgent' -ServerName $ServerName }
                # Only a content-free summary: Get-AMAConfig returns the AMA settings, agent and
                # monitoring files with at most a top-level workspaceKey redacted, and this report
                # is written to disk on every run. [PSCustomObject] also normalises its
                # hashtable result, and Select-Object reads absent properties as $null.
                $amaStatus['Configuration'] = Invoke-DiagnosticCollector -Name 'AMAStatus.Configuration' -Collector {
                    Get-AMAConfig -ServerName $ServerName | ForEach-Object { [PSCustomObject]$_ } |
                        Select-Object -Property ServerName, ConfigFound, WorkspaceId, ServiceStatus, ServiceStartType, Error
                }
                $amaStatus['DataCollection'] = Invoke-DiagnosticCollector -Name 'AMAStatus.DataCollection' -Collector { Get-DataCollectionStatus -ServerName $ServerName -WorkspaceId $WorkspaceId }
                $amaStatus['DCRStatus'] = Invoke-DiagnosticCollector -Name 'AMAStatus.DCRStatus' -Collector { Get-DCRAssociationStatus -ServerName $ServerName }
                $diagnosticResults.AMAStatus = $amaStatus
                Write-Progress -Activity "Arc Diagnostics" -Status "Checking AMA Status" -PercentComplete 60
            }

            # Connectivity Tests
            $diagnosticResults.Connectivity = @{
                Arc = Invoke-DiagnosticCollector -Name 'Connectivity.Arc' -Collector { Test-ArcConnectivity -ServerName $ServerName }
                AMA = if ($WorkspaceId) { Invoke-DiagnosticCollector -Name 'Connectivity.AMA' -Collector { Test-AMAConnectivity -ServerName $ServerName } }
                Proxy = Invoke-DiagnosticCollector -Name 'Connectivity.Proxy' -Collector { Get-ProxyConfiguration -ServerName $ServerName }
                NetworkPaths = Invoke-DiagnosticCollector -Name 'Connectivity.NetworkPaths' -Collector { Test-NetworkPaths -ServerName $ServerName }
            }
            Write-Progress -Activity "Arc Diagnostics" -Status "Testing Connectivity" -PercentComplete 70

            # Log Collection
            $diagnosticResults.Logs = @{
                Arc = Invoke-DiagnosticCollector -Name 'Logs.Arc' -Collector { Get-ArcAgentLogs -ServerName $ServerName }
                AMA = if ($WorkspaceId) { Invoke-DiagnosticCollector -Name 'Logs.AMA' -Collector { Get-AMALogs -ServerName $ServerName } }
                System = Invoke-DiagnosticCollector -Name 'Logs.System' -Collector { Get-SystemLogs -ServerName $ServerName -LastHours 24 }
                Security = Invoke-DiagnosticCollector -Name 'Logs.Security' -Collector { Get-SecurityLogs -ServerName $ServerName -LastHours 24 }
            }
            Write-Progress -Activity "Arc Diagnostics" -Status "Collecting Logs" -PercentComplete 80

            # Detailed Analysis if requested
            if ($DetailedScan) {
                $diagnosticResults.DetailedAnalysis = @{
                    CertificateChain = Invoke-DiagnosticCollector -Name 'DetailedAnalysis.CertificateChain' -Collector { Test-CertificateTrust -ServerName $ServerName }
                    ProxyConfiguration = Invoke-DiagnosticCollector -Name 'DetailedAnalysis.ProxyConfiguration' -Collector { Get-DetailedProxyConfig -ServerName $ServerName }
                    FirewallRules = Invoke-DiagnosticCollector -Name 'DetailedAnalysis.FirewallRules' -Collector { Get-FirewallConfiguration -ServerName $ServerName }
                    PerformanceMetrics = Invoke-DiagnosticCollector -Name 'DetailedAnalysis.PerformanceMetrics' -Collector { Get-PerformanceMetrics -ServerName $ServerName }
                    SecurityBaseline = Invoke-DiagnosticCollector -Name 'DetailedAnalysis.SecurityBaseline' -Collector { Test-SecurityBaseline -ServerName $ServerName }
                }
                Write-Progress -Activity "Arc Diagnostics" -Status "Performing Detailed Analysis" -PercentComplete 90
            }
        }
        catch {
            $diagnosticResults.Error = @{
                Message = $_.Exception.Message
                Time = Get-Date
                Details = $_.Exception.StackTrace
            }
            try {
                Write-Log -Message "Diagnostic collection failed: $($_.Exception.Message)" -Level Error -Component 'Start-ArcDiagnostics'
            } catch { Write-Warning "Failed to write diagnostic failure to the framework log: $($_.Exception.Message)" }
        }

        # Export the report on every collection run, also when sections failed (AR-11).
        # The file name is built from -ServerName, so every character outside a host name's
        # set (ASCII letters, digits, dots, hyphens) becomes '_': the name then holds no path
        # separator, drive colon or other character a file name cannot. -creplace, not
        # -replace: case-insensitive matching would let [A-Za-z] keep non-ASCII letters
        # such as the Kelvin sign (U+212A). Out-File honours -WhatIf.
        try {
            $fileServerName = $ServerName -creplace '[^A-Za-z0-9.-]', '_'
            $outputFile = Join-Path $OutputPath "ArcDiagnostics_$($fileServerName)_$(Get-Date -Format 'yyyyMMdd_HHmmss').json"
            $diagnosticResults | ConvertTo-Json -Depth 10 | Out-File -LiteralPath $outputFile
            Write-Verbose "Diagnostic results exported to: $outputFile"
        }
        catch {
            $diagnosticResults.Export = @{
                Status = 'Error'
                Message = $_.Exception.Message
            }
            try {
                Write-Log -Message "Diagnostic report export failed: $($_.Exception.Message)" -Level Error -Component 'Start-ArcDiagnostics'
            } catch { Write-Warning "Failed to write the export failure to the framework log: $($_.Exception.Message)" }
        }
    }

    end {
        if ($useTestData) { return }
        return [PSCustomObject]$diagnosticResults
    }
}

function ConvertTo-KqlStringLiteralValue {
    # Escape a value for use inside a single-quoted KQL string literal. In Kusto the
    # backslash escapes the enclosing quote and itself (no SQL-style '' doubling), so
    # the backslash is escaped first; otherwise "'" would become "\\'" and close the literal.
    param (
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    return $Value.Replace('\', '\\').Replace("'", "\'")
}

function Get-DataCollectionStatus {
    param (
        [string]$ServerName,
        [string]$WorkspaceId
    )

    # $ServerName goes into a KQL string literal below (N-4). Accept only a host name:
    # ASCII letters, digits, dots and hyphens, at most 253 characters, not starting with
    # '.' or '-'. \A and \z, not ^ and $: in .NET, $ also matches before a trailing
    # newline. -cnotmatch, not -notmatch: case-insensitive matching lets [A-Za-z] accept
    # non-ASCII letters such as the Kelvin sign (U+212A). This function's own warning
    # and result do not echo a rejected value.
    if ($ServerName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z') {
        $message = 'ServerName is not a valid host name (letters, digits, dots and hyphens; at most 253 characters); the Log Analytics query was not run.'
        Write-Warning "Failed to retrieve data collection status: $message"
        return @{
            Status = 'Error'
            Message = $message
        }
    }

    try {
        # Defence in depth: a valid host name has neither a quote nor a backslash.
        $kqlServerName = ConvertTo-KqlStringLiteralValue -Value $ServerName
        $query = @"
            Heartbeat
            | where TimeGenerated > ago(1h)
            | where Computer == '$kqlServerName'
            | summarize LastHeartbeat = max(TimeGenerated)
"@
        $result = Invoke-AzOperationalInsightsQuery -WorkspaceId $WorkspaceId -Query $query
        return @{
            LastHeartbeat = $result.Results.LastHeartbeat
            Status = if ($result.Results.LastHeartbeat -gt (Get-Date).AddMinutes(-10)) { "Active" } else { "Inactive" }
        }
    }
    catch {
        Write-Warning "Failed to retrieve data collection status: $_"
        return $null
    }
}

function Test-NetworkPaths {
    param ([string]$ServerName)

    $endpoints = @(
        @{
            Name = "Arc Management"
            Host = "management.azure.com"
            Port = 443
        },
        @{
            Name = "Arc Authentication"
            Host = "login.microsoftonline.com"
            Port = 443
        },
        @{
            Name = "AMA Log Analytics"
            Host = "ods.opinsights.azure.com"
            Port = 443
        },
        @{
            Name = "AMA Workspace"
            Host = "oms.opinsights.azure.com"
            Port = 443
        }
    )

    $results = foreach ($endpoint in $endpoints) {
        $test = Test-NetConnection -ComputerName $endpoint.Host -Port $endpoint.Port -WarningAction SilentlyContinue
        @{
            Endpoint = $endpoint.Name
            Target = $endpoint.Host
            Port = $endpoint.Port
            Success = $test.TcpTestSucceeded
            LatencyMS = $test.PingReplyDetails.RoundtripTime
            Error = if (-not $test.TcpTestSucceeded) { $test.TcpTestSucceeded } else { $null }
        }
    }

    return $results
}