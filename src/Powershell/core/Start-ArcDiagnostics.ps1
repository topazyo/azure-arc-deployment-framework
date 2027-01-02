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
Optional workspace identifier used for AMA-related diagnostics. With it, the command also
tests a connection to <WorkspaceId>.ods.opinsights.azure.com on port 443.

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
        # Windows PowerShell 5.1 cannot use Ignore as a preference: Write-Error would throw NotSupportedException.
        if ("$ErrorActionPreference" -eq 'Ignore') { $ErrorActionPreference = 'SilentlyContinue' }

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

        # One service's state on the target (AR-59). An absent service reads as $null
        # (AR-11); a query that fails throws, so the section reports Error rather than
        # an absent service.
        function Get-DiagnosticServiceState {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory)]
                [string]$Name,
                [Parameter(Mandatory)]
                [string]$ServerName
            )

            $service = Get-RemoteServiceStatus -ServerName $ServerName -Name $Name
            if ($null -eq $service) {
                return @{ ServiceStatus = $null; StartType = $null }
            }
            return @{ ServiceStatus = $service.Status; StartType = $service.StartType }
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
                # monitoring files, redacted by property name only (a secret under another name
                # stays), and this report is written to disk on every run. [PSCustomObject]
                # also normalises its hashtable result, and Select-Object reads absent
                # properties as $null.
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
                AMA = $(if ($WorkspaceId) { Invoke-DiagnosticCollector -Name 'Connectivity.AMA' -Collector { Test-AMAConnectivity -ServerName $ServerName } })
                Proxy = Invoke-DiagnosticCollector -Name 'Connectivity.Proxy' -Collector { Get-ProxyConfiguration -ServerName $ServerName }
                NetworkPaths = Invoke-DiagnosticCollector -Name 'Connectivity.NetworkPaths' -Collector { Test-NetworkPaths -ServerName $ServerName -WorkspaceId $WorkspaceId }
            }
            Write-Progress -Activity "Arc Diagnostics" -Status "Testing Connectivity" -PercentComplete 70

            # Log Collection
            $diagnosticResults.Logs = @{
                Arc = Invoke-DiagnosticCollector -Name 'Logs.Arc' -Collector { Get-ArcAgentLogs -ServerName $ServerName }
                AMA = $(if ($WorkspaceId) { Invoke-DiagnosticCollector -Name 'Logs.AMA' -Collector { Get-AMALogs -ServerName $ServerName } })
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
            $diagnosticResults | ConvertTo-ReportJson | Out-File -Encoding UTF8 -LiteralPath $outputFile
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
        $lastHeartbeat = $result.Results.LastHeartbeat

        # Log Analytics stores UTC, so a time without a zone is UTC. A value that cannot be read stays at
        # MinValue and is Inactive.
        $heartbeatUtc = [datetime]::MinValue
        if ($lastHeartbeat -is [datetime]) {
            $heartbeatUtc = if ($lastHeartbeat.Kind -eq 'Unspecified') { [datetime]::SpecifyKind($lastHeartbeat, 'Utc') } else { $lastHeartbeat.ToUniversalTime() }
        }
        else {
            $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
            $null = [datetime]::TryParse("$lastHeartbeat", [cultureinfo]::InvariantCulture, $styles, [ref]$heartbeatUtc)
        }

        return @{
            LastHeartbeat = $lastHeartbeat
            Status = if ($heartbeatUtc -gt [datetime]::UtcNow.AddMinutes(-10)) { "Active" } else { "Inactive" }
        }
    }
    catch {
        Write-Warning "Failed to retrieve data collection status: $_"
        return $null
    }
}

function Test-NetworkPaths {
    param (
        [string]$ServerName,
        [string]$WorkspaceId
    )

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
        }
    )

    # The Log Analytics host name starts with the workspace ID. Without an ID the host was not tested, so
    # Success is null. A malformed ID fails, and nothing is sent.
    $untested = $null
    $workspace = if ($WorkspaceId) { Get-WorkspaceEndpoint -WorkspaceId $WorkspaceId } else { $null }
    if ($workspace -and -not $workspace.Error) {
        $endpoints += @{ Name = "AMA Log Analytics"; Host = $workspace.Host; Port = 443 }
    }
    else {
        $untested = @{
            Endpoint = "AMA Log Analytics"
            Target = $null
            Port = 443
            Success = if ($workspace) { $false } else { $null }
            LatencyMS = $null
            Error = if ($workspace) { $workspace.Error } else { $null }
            NotTested = if ($workspace) { $null } else { 'Log Analytics was not tested: its host name starts with the workspace ID, and no -WorkspaceId was given.' }
        }
    }

    $results = foreach ($endpoint in $endpoints) {
        $test = Test-NetConnection -ComputerName $endpoint.Host -Port $endpoint.Port -WarningAction SilentlyContinue
        @{
            Endpoint = $endpoint.Name
            Target = $endpoint.Host
            Port = $endpoint.Port
            Success = $test.TcpTestSucceeded
            LatencyMS = if ($null -ne $test.PingReplyDetails -and "$($test.PingReplyDetails.Status)" -eq 'Success') { $test.PingReplyDetails.RoundtripTime } else { $null }
            Error = if (-not $test.TcpTestSucceeded) { $test.TcpTestSucceeded } else { $null }
            NotTested = $null
        }
    }

    if ($untested) { $results = @($results) + $untested }
    return $results
}