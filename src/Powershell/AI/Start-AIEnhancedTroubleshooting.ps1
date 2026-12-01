<#
.SYNOPSIS
Runs diagnostics, analysis and optional remediation for a server, with optional AI predictions.

.DESCRIPTION
Runs, in order:
1. Get-PredictiveInsights, only when -AIModelDirectory is given (the Python AI engine);
2. Start-ArcDiagnostics on -ServerName;
3. Invoke-ArcAnalysis on the diagnostics;
4. with -AutoRemediate, Start-ArcRemediation on the analysis findings.

Returns one report object with ServerName, WorkspaceId, Status, PredictiveInsights,
Diagnostics, Analysis, Remediation and Error. Status is 'Completed' when every step ran,
and 'Failed' when a step failed: the AI engine failed, diagnostics failed or recorded a
collection error, the analysis failed or (with -AutoRemediate) found nothing to pass on, or
the remediation failed or returned no report. Error then holds the reason, and the steps
after it did not run. Under -WhatIf nothing runs and Status is 'Skipped'.

-AutoRemediate passes the analysis findings, which are strings: Start-ArcRemediation acts
only on issues whose Component is 'Arc Service' or 'AMA Service', so it reports each
finding NotImplemented and restarts nothing. It is never given -AutoApprove.

The diagnostics report is written under .\Diagnostics and the remediation transcript and
report under .\Logs\Remediation, relative to the current directory.

.PARAMETER ServerName
Target server to troubleshoot. An empty or blank name is refused.

.PARAMETER WorkspaceId
Optional Log Analytics workspace identifier, passed to Start-ArcDiagnostics (which then
also collects the AMA section) and to Start-ArcRemediation.

.PARAMETER AIModelDirectory
Directory of the trained AI models. When given, Get-PredictiveInsights runs first and its
result is reported as PredictiveInsights; otherwise the AI engine is not called.

.PARAMETER AutoRemediate
Passes the analysis findings to Start-ArcRemediation.

.OUTPUTS
PSCustomObject

.EXAMPLE
Start-AIEnhancedTroubleshooting -ServerName 'SERVER01' -AIModelDirectory 'C:\ArcAI\models'
#>
function Start-AIEnhancedTroubleshooting {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$ServerName,
        [Parameter()]
        [string]$WorkspaceId,
        [Parameter()]
        [string]$AIModelDirectory,
        [Parameter()]
        [switch]$AutoRemediate
    )

    if (-not $PSCmdlet.ShouldProcess($ServerName, "Run AI-enhanced troubleshooting workflow")) {
        return [PSCustomObject]@{
            ServerName = $ServerName
            WorkspaceId = $WorkspaceId
            Status = 'Skipped'
            Reason = 'ShouldProcess declined execution.'
        }
    }

    $report = [ordered]@{
        ServerName = $ServerName
        WorkspaceId = $WorkspaceId
        Status = 'Running'
        PredictiveInsights = $null
        Diagnostics = $null
        Analysis = $null
        Remediation = $null
        Error = $null
    }

    try {
        # 1. Predictive insights from the AI engine, only when a model directory is given.
        if (-not [string]::IsNullOrWhiteSpace($AIModelDirectory)) {
            $report.PredictiveInsights = Get-PredictiveInsights -ServerName $ServerName -AIModelDirectory $AIModelDirectory
        }

        # 2. Diagnostics. Start-ArcDiagnostics records a collection failure as its Error instead
        # of throwing, and the sections it did not reach stay empty, which the analysis would
        # read as healthy. Reads go through Get-RemediationValue: the module runs under StrictMode.
        $diagnostics = Start-ArcDiagnostics -ServerName $ServerName -WorkspaceId $WorkspaceId
        $report.Diagnostics = $diagnostics
        $diagnosticsError = Get-RemediationValue -InputObject $diagnostics -Name 'Error'
        if ($null -ne $diagnosticsError) {
            throw "Diagnostics failed: $(Get-RemediationValue -InputObject $diagnosticsError -Name 'Message')"
        }

        # 3. Analysis. It reports its own failure with Write-Error; -ErrorAction Stop makes that
        # a failure of this run.
        $analysis = Invoke-ArcAnalysis -DiagnosticData $diagnostics -ErrorAction Stop
        $report.Analysis = $analysis

        # 4. Remediation.
        if ($AutoRemediate) {
            $findings = @(@(Get-RemediationValue -InputObject $analysis -Name 'Findings') | Where-Object { $null -ne $_ })
            if ($findings.Count -eq 0) {
                throw 'Analysis returned no findings to remediate.'
            }

            # -ErrorAction Continue: Start-ArcRemediation reports its own failure with Write-Error,
            # and a caller's -ErrorAction Stop would make that terminating and skip its end block
            # (Stop-Transcript and its report). Until PR-43 it also emits its transcript lines;
            # keep its report object only.
            $remediation = @(Start-ArcRemediation -AnalysisResults $findings -ServerName $ServerName -WorkspaceId $WorkspaceId -ErrorAction Continue) |
                Where-Object { $null -ne $_ -and $_.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject] } |
                Select-Object -Last 1
            $report.Remediation = $remediation
            if ($null -eq $remediation) {
                throw 'Remediation returned no report.'
            }
            if ((Get-RemediationValue -InputObject $remediation -Name 'Status') -eq 'Failed') {
                $remediationError = Get-RemediationValue -InputObject $remediation -Name 'Error'
                throw "Remediation failed: $(Get-RemediationValue -InputObject $remediationError -Name 'Message')"
            }
        }

        $report.Status = 'Completed'
    }
    catch {
        $report.Status = 'Failed'
        $report.Error = $_.Exception.Message
        Write-Log -Message "AI-enhanced troubleshooting failed: $($_.Exception.Message)" -Level Error -Component 'Start-AIEnhancedTroubleshooting'
    }

    return [PSCustomObject]$report
}
