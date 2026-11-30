<#
.SYNOPSIS
Analyzes collected troubleshooting phases into issues, patterns, and actions.

.DESCRIPTION
Consumes the staged output from system-state, diagnostics, and AMA collection,
applies configured analysis patterns, generates recommendations, calculates
impact scores, and returns issues prioritized for operator review.

.PARAMETER Data
Collected troubleshooting phases to analyze.

.PARAMETER ConfigPath
Pattern definition file used during analysis.

.OUTPUTS
PSCustomObject
#>
function Invoke-TroubleshootingAnalysis {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [array]$Data,
        [Parameter()]
        [string]$ConfigPath = (Join-Path $PSScriptRoot '..\..\config\analysis-patterns.json')
    )

    begin {
        $analysisResults = @{
            Timestamp = Get-Date
            Issues = @()
            Patterns = @()
            Recommendations = @()
        }

        # Load analysis patterns. The file nests them under .patterns (AR-50); a file that cannot be
        # read is recorded and the analysis still runs, since the checks below do not need it.
        $patternSet = $null
        try {
            $patternFile = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $patternSet = Get-TroubleshootingValue $patternFile 'patterns'
        }
        catch {
            $analysisResults.Error = "Failed to load analysis patterns from '$ConfigPath': $($_.Exception.Message)"
        }
    }

    process {
        try {
            # Analyze System State
            $systemState = Get-TroubleshootingPhaseData -Data $Data -Phase 'SystemState'
            $analysisResults.Issues += @(Find-SystemStateIssues -State $systemState -Patterns (Get-TroubleshootingValue $patternSet 'system'))

            # Analyze Arc Agent Issues
            $arcDiagnostics = Get-TroubleshootingPhaseData -Data $Data -Phase 'ArcDiagnostics'
            $analysisResults.Issues += @(Find-ArcAgentIssues -Diagnostics $arcDiagnostics -Patterns (Get-TroubleshootingValue $patternSet 'arcAgent'))

            # Analyze AMA Issues (if present)
            $amaDiagnostics = Get-TroubleshootingPhaseData -Data $Data -Phase 'AMADiagnostics'
            if ($null -ne $amaDiagnostics) {
                $analysisResults.Issues += @(Find-AMAIssues -Diagnostics $amaDiagnostics -Patterns (Get-TroubleshootingValue $patternSet 'amaAgent'))
            }

            # Pattern Recognition
            $analysisResults.Patterns = Find-CommonPatterns -Issues $analysisResults.Issues

            # Generate Recommendations
            $analysisResults.Recommendations = @(foreach ($issue in $analysisResults.Issues) {
                Get-IssueRecommendation -Issue $issue -Patterns $patternSet
            })

            # Calculate impact scores
            foreach ($issue in $analysisResults.Issues) {
                $issue.ImpactScore = Measure-ImpactScore -Issue $issue -Patterns $patternSet
            }

            # Prioritize Issues (kept an array: one sorted issue would otherwise unroll to itself)
            $analysisResults.Issues = @($analysisResults.Issues |
                Sort-Object -Property ImpactScore -Descending)
        }
        catch {
            Write-Verbose "Analysis failed: $($_.Exception.Message)"
            $analysisResults.Error = $_.Exception.Message
        }
    }

    end {
        return [PSCustomObject]$analysisResults
    }
}

# One key or property of a hashtable or object; $null when it, or the object, is absent. The
# module runs under StrictMode, where a dot-read of a missing key or property throws.
function Get-TroubleshootingValue {
    param ($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return , $InputObject[$Name] }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { return , $property.Value }
    return $null
}

# The Data of the first collected phase with that name (phases are hashtables when
# Start-ArcTroubleshooter builds them, objects when read back from a report).
function Get-TroubleshootingPhaseData {
    param ([object[]]$Data, [string]$Phase)
    foreach ($component in @($Data)) {
        if ((Get-TroubleshootingValue $component 'Phase') -eq $Phase) {
            return , (Get-TroubleshootingValue $component 'Data')
        }
    }
    return $null
}

<#
.SYNOPSIS
Evaluates system-state data for compatibility and resource issues.

.PARAMETER State
System-state payload to inspect.

.PARAMETER Patterns
Pattern definitions available to the analysis pass.
#>
function Find-SystemStateIssues {
    param ($State, $Patterns)

    # Get-SystemState's shape: OS.Version, Hardware.Memory.FreeGB, Hardware.Disk.FreeGB. A value
    # that was not collected raises no issue ($null -lt 2 is true in PowerShell).
    $issues = @()
    $hardware = Get-TroubleshootingValue $State 'Hardware'
    $osVersion = Get-TroubleshootingValue (Get-TroubleshootingValue $State 'OS') 'Version'
    $freeMemoryGB = Get-TroubleshootingValue (Get-TroubleshootingValue $hardware 'Memory') 'FreeGB'
    $freeDiskGB = Get-TroubleshootingValue (Get-TroubleshootingValue $hardware 'Disk') 'FreeGB'

    # Check OS Requirements
    if (-not [string]::IsNullOrEmpty([string]$osVersion) -and -not (Test-OSCompatibility -Version $osVersion)) {
        $issues += @{
            Type = "SystemRequirement"
            Component = "OperatingSystem"
            Severity = "Critical"
            Description = "OS version not compatible"
            Details = $osVersion
        }
    }

    # Check Resource Availability
    if ($null -ne $freeMemoryGB -and $freeMemoryGB -lt 2) {
        $issues += @{
            Type = "Resource"
            Component = "Memory"
            Severity = "Warning"
            Description = "Low memory available"
            Details = "Free: $($freeMemoryGB)GB"
        }
    }

    # Check Disk Space
    if ($null -ne $freeDiskGB -and $freeDiskGB -lt 5) {
        $issues += @{
            Type = "Resource"
            Component = "DiskSpace"
            Severity = "Warning"
            Description = "Low disk space"
            Details = "Free: $($freeDiskGB)GB"
        }
    }

    return $issues
}

<#
.SYNOPSIS
Extracts Arc-agent issues from diagnostics results.

.PARAMETER Diagnostics
Arc diagnostics payload to inspect.

.PARAMETER Patterns
Pattern definitions available to the analysis pass.
#>
function Find-ArcAgentIssues {
    param ($Diagnostics, $Patterns)

    # Start-ArcDiagnostics' shape: ArcStatus.ServiceStatus (himds; $null when the service is
    # absent; the key itself is absent when the collector failed) and Connectivity.Arc.Endpoints
    # (Test-ArcConnectivity: name -> @{ Url; TCP = @{ Success; Error }; DNS = @{ Success; Error } }).
    $issues = @()
    $arcStatus = Get-TroubleshootingValue $Diagnostics 'ArcStatus'

    # Check Service Status
    $serviceIssue = Get-ServiceStatusIssue -Status $arcStatus -Component 'ArcAgent' -ServiceLabel 'Arc agent service (himds)'
    if ($null -ne $serviceIssue) { $issues += $serviceIssue }

    # Check Connectivity: an endpoint counts as unreachable only when its TCP test reports failure.
    $arcConnectivity = Get-TroubleshootingValue (Get-TroubleshootingValue $Diagnostics 'Connectivity') 'Arc'
    $endpoints = Get-TroubleshootingValue $arcConnectivity 'Endpoints'
    if ($endpoints -is [System.Collections.IDictionary]) {
        foreach ($name in @($endpoints.Keys | Sort-Object)) {
            $endpoint = $endpoints[$name]
            $tcp = Get-TroubleshootingValue $endpoint 'TCP'
            if ($false -eq (Get-TroubleshootingValue $tcp 'Success')) {
                $errorText = Get-TroubleshootingValue $tcp 'Error'
                if ([string]::IsNullOrEmpty([string]$errorText)) {
                    $errorText = Get-TroubleshootingValue (Get-TroubleshootingValue $endpoint 'DNS') 'Error'
                }
                $issues += @{
                    Type = "Connectivity"
                    Component = "ArcAgent"
                    Severity = "Critical"
                    Description = "Cannot reach $name ($(Get-TroubleshootingValue $endpoint 'Url'))"
                    Details = $errorText
                }
            }
        }
    }

    return $issues
}

# The issue for one agent service's state in a diagnostics section, or $null: ServiceStatus
# $null means the service is not installed; a section without the key was not collected.
function Get-ServiceStatusIssue {
    param ($Status, [string]$Component, [string]$ServiceLabel)
    $collected = if ($Status -is [System.Collections.IDictionary]) { $Status.Contains('ServiceStatus') }
                 elseif ($null -ne $Status) { $null -ne $Status.PSObject.Properties['ServiceStatus'] }
                 else { $false }
    if (-not $collected) {
        return $null
    }
    $serviceStatus = Get-TroubleshootingValue $Status 'ServiceStatus'
    if ($null -eq $serviceStatus) {
        return @{
            Type = "Service"
            Component = $Component
            Severity = "Critical"
            Description = "$ServiceLabel not installed"
            Details = 'NotFound'
        }
    }
    if ("$serviceStatus" -ne 'Running') {
        return @{
            Type = "Service"
            Component = $Component
            Severity = "Critical"
            Description = "$ServiceLabel not running"
            Details = "$serviceStatus"
        }
    }
    return $null
}

<#
.SYNOPSIS
Extracts AMA issues from diagnostics results.

.PARAMETER Diagnostics
AMA diagnostics payload to inspect.

.PARAMETER Patterns
Pattern definitions available to the analysis pass.
#>
function Find-AMAIssues {
    param ($Diagnostics, $Patterns)

    # Start-ArcDiagnostics' AMAStatus: ServiceStatus (AzureMonitorAgent) and DataCollection
    # (Get-DataCollectionStatus: Status 'Active' | 'Inactive' | 'Error', Error with a Message).
    $issues = @()

    # Check AMA Service
    $serviceIssue = Get-ServiceStatusIssue -Status $Diagnostics -Component 'AMA' -ServiceLabel 'AMA service (AzureMonitorAgent)'
    if ($null -ne $serviceIssue) { $issues += $serviceIssue }

    # Check Data Collection (only when its status was collected)
    $dataCollection = Get-TroubleshootingValue $Diagnostics 'DataCollection'
    $collectionStatus = Get-TroubleshootingValue $dataCollection 'Status'
    if ($null -ne $collectionStatus -and "$collectionStatus" -ne 'Active') {
        $collectionDetails = Get-TroubleshootingValue $dataCollection 'Message'
        $issues += @{
            Type = "DataCollection"
            Component = "AMA"
            Severity = "Warning"
            Description = "Data collection inactive"
            Details = if ($null -ne $collectionDetails) { $collectionDetails } else { "Status: $collectionStatus" }
        }
    }

    return $issues
}

function Find-CommonPatterns {
    <#
    .SYNOPSIS
        Identifies common patterns across multiple issues.
    #>
    param (
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [array]$Issues
    )

    $patterns = @()

    if ($null -eq $Issues -or $Issues.Count -eq 0) {
        return $patterns
    }

    # Group issues by type
    $byType = $Issues | Group-Object -Property Type
    foreach ($group in $byType) {
        if ($group.Count -gt 1) {
            $patterns += @{
                PatternType = "RecurringIssueType"
                Type = $group.Name
                Count = $group.Count
                Severity = ($group.Group | ForEach-Object { $_.Severity } | Sort-Object -Unique)[0]
                Description = "Multiple $($group.Name) issues detected ($($group.Count) occurrences)"
            }
        }
    }

    # Group issues by component
    $byComponent = $Issues | Group-Object -Property Component
    foreach ($group in $byComponent) {
        if ($group.Count -gt 1) {
            $patterns += @{
                PatternType = "ComponentConcentration"
                Component = $group.Name
                Count = $group.Count
                Description = "Multiple issues in $($group.Name) component"
            }
        }
    }

    # Check for cascading failures
    # @(...): under StrictMode, .Count on an empty or single pipeline result throws.
    $serviceIssues = @($Issues | Where-Object { $_.Type -eq 'Service' })
    $connectivityIssues = @($Issues | Where-Object { $_.Type -eq 'Connectivity' })
    if ($serviceIssues.Count -gt 0 -and $connectivityIssues.Count -gt 0) {
        $patterns += @{
            PatternType = "CascadingFailure"
            Description = "Service and connectivity issues suggest cascading failure"
            Severity = "Critical"
        }
    }

    return $patterns
}

function Get-IssueRecommendation {
    <#
    .SYNOPSIS
        Generates recommendations for identified issues.
    #>
    param (
        [Parameter(Mandatory)]
        [object]$Issue,

        [Parameter()]
        [object]$Patterns
    )

    $recommendation = @{
        IssueType = $Issue.Type
        Component = $Issue.Component
        Severity = $Issue.Severity
        Actions = @()
        Priority = switch ($Issue.Severity) {
            'Critical' { 1 }
            'High' { 2 }
            'Warning' { 3 }
            'Medium' { 3 }
            'Low' { 4 }
            default { 3 }
        }
    }

    # Generate recommendations based on issue type
    switch ($Issue.Type) {
        'Service' {
            $recommendation.Actions += "Check service status: Get-Service $($Issue.Component)"
            $recommendation.Actions += "Review Windows Event Log for errors"
            if ($Issue.Component -eq 'ArcAgent') {
                $recommendation.Actions += "Restart Arc agent: Restart-Service himds"
            }
            elseif ($Issue.Component -eq 'AMA') {
                $recommendation.Actions += "Restart AMA: Restart-Service AzureMonitorAgent"
            }
        }
        'Connectivity' {
            $recommendation.Actions += "Verify network connectivity to Azure endpoints"
            $recommendation.Actions += "Check proxy configuration"
            $recommendation.Actions += "Validate firewall rules for HTTPS (443)"
        }
        'Resource' {
            if ($Issue.Component -eq 'Memory') {
                $recommendation.Actions += "Identify high memory processes"
                $recommendation.Actions += "Consider increasing memory"
            }
            elseif ($Issue.Component -eq 'DiskSpace') {
                $recommendation.Actions += "Clean up temporary files"
                $recommendation.Actions += "Archive old data"
            }
        }
        'DataCollection' {
            $recommendation.Actions += "Verify Data Collection Rule configuration"
            $recommendation.Actions += "Check DCR association"
            $recommendation.Actions += "Validate workspace permissions"
        }
        'SystemRequirement' {
            $recommendation.Actions += "Review OS compatibility requirements"
            $recommendation.Actions += "Consider upgrading OS version"
        }
        default {
            $recommendation.Actions += "Review issue details and investigate"
            $recommendation.Actions += "Check relevant logs"
        }
    }

    return [PSCustomObject]$recommendation
}

function Measure-ImpactScore {
    <#
    .SYNOPSIS
        Measures impact score for an issue based on severity and patterns.
    #>
    param (
        [Parameter(Mandatory)]
        [object]$Issue,

        [Parameter()]
        [object]$Patterns
    )

    # Base score from severity
    $baseScore = switch ($Issue.Severity) {
        'Critical' { 100 }
        'High' { 75 }
        'Warning' { 50 }
        'Medium' { 50 }
        'Low' { 25 }
        'Information' { 10 }
        default { 25 }
    }

    # Component multiplier
    $componentMultiplier = switch ($Issue.Component) {
        'ArcAgent' { 1.5 }
        'AMA' { 1.3 }
        'OperatingSystem' { 1.4 }
        'Memory' { 1.2 }
        'DiskSpace' { 1.1 }
        default { 1.0 }
    }

    # Type multiplier
    $typeMultiplier = switch ($Issue.Type) {
        'Service' { 1.4 }
        'Connectivity' { 1.3 }
        'SystemRequirement' { 1.5 }
        'Resource' { 1.1 }
        'DataCollection' { 1.2 }
        default { 1.0 }
    }

    $score = [math]::Round($baseScore * $componentMultiplier * $typeMultiplier, 2)

    # Cap at 200
    return [math]::Min($score, 200)
}

function Test-OSCompatibility {
    <#
    .SYNOPSIS
        Tests if OS version is compatible with Azure Arc.
    #>
    param (
        [Parameter()]
        [string]$Version
    )

    if ([string]::IsNullOrEmpty($Version)) {
        return $false
    }

    # Extract major version
    if ($Version -match '^(\d+)\.') {
        $majorVersion = [int]$Matches[1]
        # Windows Server 2012 R2 (6.3) and later, or Windows 10 (10.0) and later
        return ($majorVersion -ge 10) -or ($majorVersion -eq 6 -and $Version -match '^6\.[23]')
    }

    return $false
}