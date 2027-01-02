<#
.SYNOPSIS
Restarts the Azure Arc or Azure Monitor agent service on a server for the issues that call for it.

.DESCRIPTION
Reads each issue's Component and acts only where a remediation is implemented:
- 'Arc Service' restarts the Azure Arc agent service (himds) on -ServerName;
- 'AMA Service' restarts the Azure Monitor Agent service (AzureMonitorAgent) on -ServerName;
- any other issue (another component, no Component, or a plain string such as an
  Invoke-ArcAnalysis finding) is reported NotImplemented and changes nothing.

A restart runs Restart-Service on the server through Invoke-Command (in-process when
-ServerName is this computer: localhost, '.' or its own name), then reads the service
back with Get-RemoteServiceStatus; anything but Running fails the action. Each restart
asks for confirmation (ConfirmImpact High), once per restart: -AutoApprove answers it,
-WhatIf skips every restart, and an explicit -Confirm still asks with -AutoApprove.

The run ends with Test-DeploymentHealth. Status is Success only when every issue was
restarted and verified and the health check passed, PartialSuccess otherwise, and
Failed when the run stopped on an error. No configuration backup, rollback, or other
remediation is performed: those are not implemented.

.PARAMETER AnalysisResults
Issues to remediate; each is read for its Component (a dictionary key or a property).

.PARAMETER ServerName
Target server for remediation.

.PARAMETER WorkspaceId
Optional workspace identifier. The restarts do not use it; the final health check
currently validates AMA whether or not it is given.

.PARAMETER AutoApprove
Answers the confirmation prompt of each restart. -WhatIf and an explicit -Confirm still apply.

.PARAMETER LogPath
Directory used for remediation transcripts and logs.

.OUTPUTS
PSCustomObject

.EXAMPLE
Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName 'SERVER01' -AutoApprove
#>
function Start-ArcRemediation {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [array]$AnalysisResults,
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [string]$WorkspaceId,
        [Parameter()]
        [switch]$AutoApprove,
        [Parameter()]
        [string]$LogPath = ".\Logs\Remediation"
    )

    begin {
        # Windows PowerShell 5.1 cannot use Ignore as a preference: Write-Error would throw NotSupportedException.
        if ("$ErrorActionPreference" -eq 'Ignore') { $ErrorActionPreference = 'SilentlyContinue' }

        # The confirmation is asked by Repair-ArcService and Repair-AMAService, which inherit this
        # scope's $ConfirmPreference and $WhatIfPreference: -WhatIf still skips every restart, and
        # an explicit -Confirm still asks.
        if ($AutoApprove -and -not $PSBoundParameters.ContainsKey('Confirm')) {
            $ConfirmPreference = 'None'
        }

        $remediationState = @{
            ServerName = $ServerName
            StartTime = Get-Date
            Actions = @()
            Status = "Starting"
        }

        # Ensure log directory exists
        if (-not (Test-Path $LogPath)) {
            New-Item -Path $LogPath -ItemType Directory -Force | Out-Null
        }

        # Start logging. The cmdlet's status line would be a second output object (AR-55).
        $logFile = Join-Path $LogPath "Remediation_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
        # Under -WhatIf, Start-Transcript starts and returns nothing: the flag is $false.
        $transcriptStarted = [bool](Start-Transcript -Path $logFile)
    }

    process {
        try {
            foreach ($issue in $AnalysisResults) {
                $component = Get-RemediationComponent -Issue $issue
                # The action records the component, not the issue: the issue can be a whole
                # analysis object, and the actions reach the report and the transcript.
                $remediationAction = @{
                    Component = $component
                    StartTime = Get-Date
                    Status = "Pending"
                }

                $result = $null
                if ($component -eq 'Arc Service') {
                    $result = Repair-ArcService -ServerName $ServerName
                }
                elseif ($component -eq 'AMA Service') {
                    $result = Repair-AMAService -ServerName $ServerName
                }

                if ($null -eq $result) {
                    $remediationAction.Status = 'NotImplemented'
                    $remediationAction.Reason = if ($null -eq $component) {
                        'No remediation is implemented for an issue with no Component.'
                    } else {
                        "No remediation is implemented for component '$component'."
                    }
                }
                else {
                    $remediationAction.Result = $result
                    switch ($result['Status']) {
                        'Completed' { $remediationAction.Status = 'Success' }
                        'Skipped' {
                            $remediationAction.Status = 'Skipped'
                            $remediationAction.Reason = 'Not approved'
                        }
                        default { $remediationAction.Status = 'Failed' }
                    }
                }

                $remediationAction.EndTime = Get-Date
                $remediationState.Actions += $remediationAction
            }

            # Final health check
            $finalHealth = Test-DeploymentHealth -ServerName $ServerName -ValidateAMA:($null -ne $WorkspaceId)
            $remediationState.FinalHealth = $finalHealth
            $healthSuccess = Get-RemediationValue -InputObject $finalHealth -Name 'Success'
            $healthy = $healthSuccess -is [bool] -and $healthSuccess
            $allRemediated = @($remediationState.Actions | Where-Object { $_['Status'] -ne 'Success' }).Count -eq 0
            $remediationState.Status = if ($healthy -and $allRemediated) { "Success" } else { "PartialSuccess" }
        }
        catch {
            $remediationState.Status = "Failed"
            $remediationState.Error = @{
                Message = $_.Exception.Message
                Time = Get-Date
                Details = $_.Exception.StackTrace
            }

            Write-Log -Message "Remediation failed: $($_.Exception.Message)" -Level Error -Component 'Start-ArcRemediation'
            Write-Error -ErrorRecord $_
        }
    }

    end {
        $remediationState.EndTime = Get-Date
        if ($transcriptStarted) { Stop-Transcript | Out-Null }

        # Export remediation report
        $reportPath = Join-Path $LogPath "RemediationReport_$(Get-Date -Format 'yyyyMMdd_HHmmss').json"
        $remediationState | ConvertTo-ReportJson | Out-File -Encoding UTF8 $reportPath

        return [PSCustomObject]$remediationState
    }
}

# A key's value from a dictionary or a property's value from an object, else $null. The module
# runs under StrictMode, where a dot-read of a missing key or property throws.
function Get-RemediationValue {
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

# An issue's Component as one string, or $null when it has none (no key or property, $null,
# empty or blank). A string issue has no Component.
function Get-RemediationComponent {
    param([AllowNull()][object]$Issue)
    $value = Get-RemediationValue -InputObject $Issue -Name 'Component'
    if ($null -eq $value) { return $null }
    $text = [string]$value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text
}

# Invoke-Command's -ComputerName for a target: none for this computer, so the block runs
# in-process without WinRM (the rule Get-RemoteServiceStatus uses).
function Get-RemediationRemoteParameter {
    param([string]$ServerName)
    $remoteParams = @{}
    if (@($env:COMPUTERNAME, 'localhost', '.') -notcontains $ServerName) {
        $remoteParams.ComputerName = $ServerName
    }
    return $remoteParams
}

# Throws unless the service reads Running on the target after a restart.
function Assert-RemediationServiceRunning {
    param([string]$ServerName, [string]$Name)
    $service = Get-RemoteServiceStatus -ServerName $ServerName -Name $Name
    if ($null -eq $service) {
        throw "Service $Name was not found on $ServerName after the restart."
    }
    $status = "$(Get-RemediationValue -InputObject $service -Name 'Status')"
    if ($status -ne 'Running') {
        throw "Service $Name on $ServerName is '$status' after the restart, not Running."
    }
}

<#
.SYNOPSIS
Restarts the Azure Arc agent service (himds) on a server.

.DESCRIPTION
Asks for confirmation (ConfirmImpact High), runs Restart-Service through Invoke-Command on
the server (in-process for this computer), and verifies the service reads Running there.
Returns Status Completed, Skipped (not confirmed) or Failed with Error.
#>
function Repair-ArcService {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param (
        [Parameter(Mandatory)]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$ServerName
    )

    $result = @{
        Component = "Arc Service"
        Status = "Pending"
        Success = $false
        Actions = @()
    }

    try {
        if (-not $PSCmdlet.ShouldProcess($ServerName, 'Restart the Azure Arc agent service (himds)')) {
            $result.Status = 'Skipped'
            return $result
        }

        $remoteParams = Get-RemediationRemoteParameter -ServerName $ServerName
        # Restart-Service has no -ComputerName. In-process, Invoke-Command's -ErrorAction does not
        # stop on an error inside the block, so Restart-Service stops on its own.
        $null = Invoke-Command @remoteParams -ScriptBlock {
            param($ServiceName)
            Restart-Service -Name $ServiceName -Force -ErrorAction Stop
        } -ArgumentList 'himds' -ErrorAction Stop
        $result.Actions += "Restarted himds on $ServerName"

        Assert-RemediationServiceRunning -ServerName $ServerName -Name 'himds'
        $result.Actions += "Verified himds is Running on $ServerName"
        $result.Success = $true
        $result.Status = 'Completed'
    }
    catch {
        $result.Status = 'Failed'
        $result.Error = $_.Exception.Message
    }

    return $result
}

<#
.SYNOPSIS
Restarts the Azure Monitor Agent service (AzureMonitorAgent) on a server.

.DESCRIPTION
Asks for confirmation (ConfirmImpact High), runs Restart-Service through Invoke-Command on
the server (in-process for this computer), and verifies the service reads Running there.
Returns Status Completed, Skipped (not confirmed) or Failed with Error.
#>
function Repair-AMAService {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param (
        [Parameter(Mandatory)]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$ServerName
    )

    $result = @{
        Component = "AMA Service"
        Status = "Pending"
        Success = $false
        Actions = @()
    }

    try {
        if (-not $PSCmdlet.ShouldProcess($ServerName, 'Restart the Azure Monitor Agent service (AzureMonitorAgent)')) {
            $result.Status = 'Skipped'
            return $result
        }

        $remoteParams = Get-RemediationRemoteParameter -ServerName $ServerName
        # Restart-Service has no -ComputerName. In-process, Invoke-Command's -ErrorAction does not
        # stop on an error inside the block, so Restart-Service stops on its own.
        $null = Invoke-Command @remoteParams -ScriptBlock {
            param($ServiceName)
            Restart-Service -Name $ServiceName -Force -ErrorAction Stop
        } -ArgumentList 'AzureMonitorAgent' -ErrorAction Stop
        $result.Actions += "Restarted AzureMonitorAgent on $ServerName"

        Assert-RemediationServiceRunning -ServerName $ServerName -Name 'AzureMonitorAgent'
        $result.Actions += "Verified AzureMonitorAgent is Running on $ServerName"
        $result.Success = $true
        $result.Status = 'Completed'
    }
    catch {
        $result.Status = 'Failed'
        $result.Error = $_.Exception.Message
    }

    return $result
}
