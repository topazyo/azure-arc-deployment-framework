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
Pattern definition file used during analysis. Defaults to analysis-patterns.json in the module's
config folder (installed or repository layout).

.OUTPUTS
PSCustomObject
#>
function Invoke-TroubleshootingAnalysis {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [array]$Data,
        [Parameter()]
        [string]$ConfigPath
    )

    begin {
        # Unbound, the patterns file comes from the config folder the module resolved for its
        # installed or repository layout (AR-23); this file dot-sourced on its own reads the
        # repository's src\config.
        if (-not $PSBoundParameters.ContainsKey('ConfigPath')) {
            $configRoot = Get-Variable -Name ConfigPath -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            if (-not $configRoot) { $configRoot = Join-Path $PSScriptRoot '..\..\config' }
            $ConfigPath = Join-Path $configRoot 'analysis-patterns.json'
        }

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
            $patternFile = Get-Content -LiteralPath $ConfigPath -Encoding UTF8 -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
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
                Sort-Object -Property { $_.ImpactScore } -Descending)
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
    # that was not collected raises no issue of its own ($null -lt 2 is true in PowerShell), but a
    # collection that failed (Get-SystemState's Error) is reported, so a failed run never reads as
    # a healthy one.
    $issues = @()
    $stateError = Get-TroubleshootingValue $State 'Error'
    if ($null -ne $stateError) {
        $stateMessage = Get-TroubleshootingValue $stateError 'Message'
        $issues += Get-CollectionIssue -Component 'System' -Description 'System state could not be collected' `
            -Details $(if ($null -ne $stateMessage) { $stateMessage } else { "$stateError" })
    }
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
    # absent) and Connectivity.Arc (Test-ArcConnectivity: Success, Error and Endpoints, name ->
    # @{ Url; TCP, SSL and DNS = @{ Success; Error } }). A section its collector could
    # not fill (@{ Status; Message }) is reported as a Diagnostics issue, never as healthy.
    $issues = @()
    $arcStatus = Get-TroubleshootingValue $Diagnostics 'ArcStatus'

    # Check Service Status
    $failure = Get-CollectionFailure $arcStatus
    if ($null -ne $failure) {
        $issues += Get-CollectionIssue -Component 'ArcAgent' -Description 'Arc agent service state could not be collected' -Details $failure
    }
    else {
        $serviceIssue = Get-ServiceStatusIssue -Status $arcStatus -Component 'ArcAgent' -ServiceLabel 'Arc agent service (himds)'
        if ($null -ne $serviceIssue) { $issues += $serviceIssue }
    }

    # Check Connectivity: an endpoint counts as unreachable only when its TCP test reports failure.
    # When TCP works and the TLS test reports failure, the issue names TLS.
    $arcConnectivity = Get-TroubleshootingValue (Get-TroubleshootingValue $Diagnostics 'Connectivity') 'Arc'
    $endpointIssues = 0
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
                $endpointIssues++
            }
            elseif ($false -eq (Get-TroubleshootingValue (Get-TroubleshootingValue $endpoint 'SSL') 'Success')) {
                $issues += @{
                    Type = "Connectivity"
                    Component = "ArcAgent"
                    Severity = "Critical"
                    Description = "TLS connection failed to $name ($(Get-TroubleshootingValue $endpoint 'Url'))"
                    Details = Get-TroubleshootingValue (Get-TroubleshootingValue $endpoint 'SSL') 'Error'
                }
                $endpointIssues++
            }
        }
    }
    # A failed collector, or a test that failed before any endpoint result (Test-ArcConnectivity
    # pings the target first), leaves connectivity unverified.
    $failure = Get-CollectionFailure $arcConnectivity
    if ($null -eq $failure -and $endpointIssues -eq 0 -and $false -eq (Get-TroubleshootingValue $arcConnectivity 'Success')) {
        $connectivityError = Get-TroubleshootingValue $arcConnectivity 'Error'
        $failure = if ($null -ne $connectivityError) { "$connectivityError" } else { 'Success = False with no endpoint result' }
    }
    if ($null -ne $failure) {
        $issues += Get-CollectionIssue -Component 'ArcAgent' -Description 'Arc connectivity could not be verified' -Details $failure
    }

    return $issues
}

# "<Status>: <text>" when a collector could not fill the section (Start-ArcDiagnostics'
# Invoke-DiagnosticCollector records Error or NotImplemented with a Message; NotSupported is
# accepted for a probe that cannot run from here; Test-ArcConnectivity's own failure is Status
# Error with the text in Error), otherwise $null.
function Get-CollectionFailure {
    param ($Section)
    $status = Get-TroubleshootingValue $Section 'Status'
    if ($null -eq $status -or @('Error', 'NotImplemented', 'NotSupported') -notcontains "$status") {
        return $null
    }
    $text = Get-TroubleshootingValue $Section 'Message'
    if ($null -eq $text) { $text = Get-TroubleshootingValue $Section 'Error' }
    return "${status}: $text"
}

# A Warning issue for diagnostics data that could not be collected.
function Get-CollectionIssue {
    param ([string]$Component, [string]$Description, $Details)
    @{
        Type = "Diagnostics"
        Component = $Component
        Severity = "Warning"
        Description = $Description
        Details = $Details
    }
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
    # (Get-DataCollectionStatus: Status 'Active' | 'Inactive', 'Error' with a Message, or $null
    # when its query failed). Sections that could not be collected are Diagnostics issues.
    $issues = @()

    # Check AMA Service
    $failure = Get-CollectionFailure $Diagnostics
    if ($null -ne $failure) {
        $issues += Get-CollectionIssue -Component 'AMA' -Description 'AMA service state could not be collected' -Details $failure
    }
    else {
        $serviceIssue = Get-ServiceStatusIssue -Status $Diagnostics -Component 'AMA' -ServiceLabel 'AMA service (AzureMonitorAgent)'
        if ($null -ne $serviceIssue) { $issues += $serviceIssue }
    }

    # Check Data Collection
    $dataCollection = Get-TroubleshootingValue $Diagnostics 'DataCollection'
    $failure = Get-CollectionFailure $dataCollection
    $queried = $Diagnostics -is [System.Collections.IDictionary] -and $Diagnostics.Contains('DataCollection')
    if ($null -eq $failure -and $queried -and $null -eq $dataCollection) {
        $failure = 'Get-DataCollectionStatus returned no result'
    }
    if ($null -ne $failure) {
        $issues += Get-CollectionIssue -Component 'AMA' -Description 'AMA data collection status could not be collected' -Details $failure
    }
    else {
        $collectionStatus = Get-TroubleshootingValue $dataCollection 'Status'
        if ($null -ne $collectionStatus -and "$collectionStatus" -ne 'Active') {
            $issues += @{
                Type = "DataCollection"
                Component = "AMA"
                Severity = "Warning"
                Description = "Data collection inactive"
                Details = "Status: $collectionStatus"
            }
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
    # Script-block properties: issues are hashtables on the live path, objects in some callers.
    $byType = $Issues | Group-Object -Property { $_.Type }
    foreach ($group in $byType) {
        if ($group.Count -gt 1) {
            $patterns += @{
                PatternType = "RecurringIssueType"
                Type = $group.Name
                Count = $group.Count
                Severity = @($group.Group | ForEach-Object { $_.Severity } | Sort-Object -Unique)[0]
                Description = "Multiple $($group.Name) issues detected ($($group.Count) occurrences)"
            }
        }
    }

    # Group issues by component
    $byComponent = $Issues | Group-Object -Property { $_.Component }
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