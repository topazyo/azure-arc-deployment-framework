<#
.SYNOPSIS
Analyzes Arc diagnostic data and produces findings, recommendations, and a risk score.

.DESCRIPTION
Consumes diagnostic data from Arc and optional AMA sources and returns stable
findings, remediation-oriented recommendations and a risk score for downstream
workflows. An Arc service state that could not be read is reported as a finding,
not as healthy.

.PARAMETER DiagnosticData
Diagnostic data produced by Arc diagnostics collection: the object Start-ArcDiagnostics
returns, or a hashtable or ordered dictionary with the same keys. Nested sections such as
ArcStatus may be either shape too. A missing key reads as absent. Any other type (a string,
an array of results) is refused with an ArgumentException.

.PARAMETER IncludeAMA
Includes AMA-related analysis when AMA status data is present.

.PARAMETER ConfigPath
Reserved. The analysis does not read an analysis-patterns file yet, so this path is
accepted and ignored.

.OUTPUTS
PSCustomObject

.EXAMPLE
Invoke-ArcAnalysis -DiagnosticData $diagnostics -IncludeAMA
#>
function Invoke-ArcAnalysis {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [object]$DiagnosticData,
        [Parameter()]
        [switch]$IncludeAMA,
        [Parameter()]
        [string]$ConfigPath
    )

    begin {
        # Any other input (report text not converted from JSON, an array of results) would
        # read as no data and score as healthy, so it is refused. Checked here, not with
        # ValidateScript, which validates an array's elements one by one.
        $isDictionary = $DiagnosticData -is [System.Collections.IDictionary]
        $isObject = $DiagnosticData.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
        if (-not ($isDictionary -or $isObject)) {
            throw [System.ArgumentException]::new('DiagnosticData must be a hashtable, an ordered dictionary or a PSCustomObject such as Start-ArcDiagnostics returns.', 'DiagnosticData')
        }

        # Reads one key of a dictionary or one property of an object, $null when absent
        # (AR-13). Start-ArcDiagnostics returns an object whose sections are hashtables;
        # under the module's StrictMode a dot-read of a missing name throws.
        function Get-DiagValue {
            param($InputObject, [string]$Name)
            if ($null -eq $InputObject) { return $null }
            if ($InputObject -is [System.Collections.IDictionary]) {
                if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
                return $null
            }
            $property = $InputObject.PSObject.Properties[$Name]
            if ($null -ne $property) { return $property.Value }
            return $null
        }

        # Whether the key or property exists, even when its value is $null.
        function Test-DiagName {
            param($InputObject, [string]$Name)
            if ($null -eq $InputObject) { return $false }
            if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject.Contains($Name) }
            return $null -ne $InputObject.PSObject.Properties[$Name]
        }

        $analysisResults = @{
            Timestamp = Get-Date
            ServerName = Get-DiagValue -InputObject $DiagnosticData -Name 'ServerName'
            Findings = @()
            Recommendations = @()
            RiskScore = 0.0
        }
    }

    process {
        # Reached when the caller silences the throw above: refused input gets no result and no score.
        if (-not ($isDictionary -or $isObject)) { return }
        try {
            $findings = New-Object System.Collections.Generic.List[string]
            $recommendations = New-Object System.Collections.Generic.List[string]

            # Always include a baseline finding so callers have stable output.
            $findings.Add('ArcAnalysis:Completed')

            # Arc service status (supports either Service or ServiceStatus field). A state
            # that could not be read fails closed: Start-ArcDiagnostics records an absent
            # himds service as ServiceStatus $null, and a failed query as the collector's
            # Status (Error, NotImplemented) in place of ServiceStatus. Any other Status
            # without a service state is also unknown, never healthy.
            $arcStatus = Get-DiagValue -InputObject $DiagnosticData -Name 'ArcStatus'
            if ($null -ne $arcStatus) {
                $serviceStatus = Get-DiagValue -InputObject $arcStatus -Name 'ServiceStatus'
                if ($null -eq $serviceStatus) {
                    $serviceStatus = Get-DiagValue -InputObject $arcStatus -Name 'Service'
                }
                $collectorStatus = Get-DiagValue -InputObject $arcStatus -Name 'Status'

                if ($null -ne $serviceStatus) {
                    # An empty state (Win32_Service without a State) is not running, as
                    # Invoke-TroubleshootingAnalysis reads it.
                    if ($serviceStatus -ne 'Running') {
                        $findings.Add('Arc:ServiceNotRunning')
                        $recommendations.Add('Restart the Azure Arc agent service (himds).')
                    } else {
                        $findings.Add('Arc:ServiceRunning')
                    }
                } elseif (Test-DiagName -InputObject $arcStatus -Name 'ServiceStatus') {
                    $findings.Add('Arc:ServiceNotFound')
                    $recommendations.Add('Install or reconnect the Azure Arc agent: the himds service was not found.')
                } elseif (-not [string]::IsNullOrWhiteSpace([string]$collectorStatus)) {
                    $findings.Add('Arc:ServiceStatusUnknown')
                    $recommendations.Add("Re-run diagnostics: the Azure Arc agent service state could not be read ($collectorStatus).")
                }
            }

            # AMA analysis (only when requested)
            $amaStatus = Get-DiagValue -InputObject $DiagnosticData -Name 'AMAStatus'
            if ($IncludeAMA -and $null -ne $amaStatus) {
                $findings.Add('AMA')
                $recommendations.Add('Verify Azure Monitor Agent (AMA) service health and DCR assignment.')
            }

            if ($recommendations.Count -eq 0) {
                $recommendations.Add('No immediate remediation required; continue monitoring.')
            }

            # Risk score: simple heuristic returning a stable double in [0,1].
            $risk = 0.1
            if ($findings -contains 'Arc:ServiceNotRunning' -or $findings -contains 'Arc:ServiceNotFound') {
                $risk = 0.9
            } elseif ($findings -contains 'Arc:ServiceStatusUnknown') {
                $risk = 0.5
            }
            $analysisResults.Findings = @($findings)
            $analysisResults.Recommendations = @($recommendations)
            $analysisResults.RiskScore = [double]$risk
        }
        catch {
            Write-Log -Message "Arc analysis failed: $($_.Exception.Message)" -Level Error -Component 'Invoke-ArcAnalysis'
            Write-Error -ErrorRecord $_
            $analysisResults.Error = $_.Exception.Message
        }
    }

    end {
        if (-not ($isDictionary -or $isObject)) { return }
        return [PSCustomObject]$analysisResults
    }
}

function Analyze-ArcHealth {
    param ($Status, $Patterns)

    $findings = @()

    # Service Status Analysis
    if ($Status.ServiceStatus -ne "Running") {
        $findings += @{
            Component = "Arc Service"
            Category = "Service Health"
            Severity = "Critical"
            Finding = "Arc service is not running"
            Impact = "Agent is not functional"
            Context = $Status.ServiceStatus
        }
    }

    # Configuration Analysis
    if ($Status.Configuration) {
        foreach ($pattern in $Patterns.ConfigurationPatterns) {
            if (Test-Pattern -Data $Status.Configuration -Pattern $pattern) {
                $findings += @{
                    Component = "Arc Configuration"
                    Category = "Configuration"
                    Severity = $pattern.Severity
                    Finding = $pattern.Description
                    Impact = $pattern.Impact
                    Context = $pattern.MatchedValue
                }
            }
        }
    }

    # Heartbeat Analysis
    if ($Status.LastHeartbeat) {
        $heartbeatAge = (Get-Date) - $Status.LastHeartbeat
        if ($heartbeatAge.TotalMinutes -gt 15) {
            $findings += @{
                Component = "Arc Heartbeat"
                Category = "Connectivity"
                Severity = "Warning"
                Finding = "No recent heartbeat detected"
                Impact = "Agent may be disconnected"
                Context = "Last heartbeat: $($Status.LastHeartbeat)"
            }
        }
    }

    return $findings
}

function Analyze-AMAHealth {
    param ($Status, $Patterns)

    $findings = @()

    # Service Status Analysis
    if ($Status.ServiceStatus -ne "Running") {
        $findings += @{
            Component = "AMA Service"
            Category = "Service Health"
            Severity = "Critical"
            Finding = "AMA service is not running"
            Impact = "Data collection is not functional"
            Context = $Status.ServiceStatus
        }
    }

    # Data Collection Analysis
    if ($Status.DataCollection.Status -ne "Active") {
        $findings += @{
            Component = "Data Collection"
            Category = "Monitoring"
            Severity = "Warning"
            Finding = "Data collection is not active"
            Impact = "Monitoring data may be missing"
            Context = $Status.DataCollection.Status
        }
    }

    # DCR Status Analysis
    if ($Status.DCRStatus.State -ne "Enabled") {
        $findings += @{
            Component = "DCR"
            Category = "Configuration"
            Severity = "Warning"
            Finding = "Data Collection Rules not properly configured"
            Impact = "Data collection may be incomplete"
            Context = $Status.DCRStatus.State
        }
    }

    return $findings
}