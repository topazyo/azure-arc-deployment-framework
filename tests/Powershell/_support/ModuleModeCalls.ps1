# tests/Powershell/_support/ModuleModeCalls.ps1
#
# One representative call per AzureArcFramework.psd1 export, run by
# Invoke-InFramework in a fresh module session (AR-85). The calls must not reach
# a real host, Azure or the user's credentials:
#   - server names are under '.invalid' (RFC 6761), which never resolves, so
#     WinRM, ping and TCP checks fail locally instead of authenticating anywhere;
#   - Test-Connectivity gets one endpoint, a closed loopback port, instead of its
#     built-in Azure endpoints;
#   - Test-ArcPrerequisites tests TCP 443 to fixed Azure endpoints from this
#     computer, so the calls that reach it first define a global Test-NetConnection
#     that answers 'not reachable' (a global function outranks the cmdlet when the
#     module looks the command up);
#   - Invoke-InFramework empties the Az context, so no cached login is used;
#   - -WhatIf where the export supports it, and outputs go under the child's
#     working directory (a sandbox).

$script:ModuleModeServer = 'TEST-SRV.invalid'
$script:ModuleModeNoAzureTcp = 'function global:Test-NetConnection { [CmdletBinding()] param([string]$ComputerName, [int]$Port) [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $false; ModuleModeStub = $true } }; '

$script:ModuleModeCalls = [ordered]@{
    'Initialize-ArcDeployment'        = "Initialize-ArcDeployment -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroupName 'rg-smoke' -Location 'eastus' -WhatIf"
    'New-ArcDeployment'               = "New-ArcDeployment -ServerName 'TEST-SRV.invalid' -ResourceGroupName 'rg-smoke' -SubscriptionId '00000000-0000-0000-0000-000000000000' -Location 'eastus' -TenantId '00000000-0000-0000-0000-000000000000' -WhatIf"
    'Start-ArcTroubleshooter'         = "Start-ArcTroubleshooter -ServerName 'TEST-SRV.invalid' -WhatIf"
    'Test-ArcPrerequisites'           = $script:ModuleModeNoAzureTcp + "Test-ArcPrerequisites -ServerName 'TEST-SRV.invalid'"
    'Deploy-ArcAgent'                 = $script:ModuleModeNoAzureTcp + "Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -WhatIf"
    'Start-ArcDiagnostics'            = "Start-ArcDiagnostics -ServerName 'TEST-SRV.invalid' -OutputPath (Join-Path (Get-Location).Path 'diag') -WhatIf"
    'Invoke-ArcAnalysis'              = "Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'TEST-SRV.invalid'; Timestamp = (Get-Date) }"
    'Start-ArcRemediation'            = "Start-ArcRemediation -ServerName 'TEST-SRV.invalid' -AnalysisResults @([pscustomobject]@{ Category = 'Smoke'; Severity = 'Low' }) -WhatIf"
    'Test-DeploymentHealth'           = "Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'"
    'Start-AIEnhancedTroubleshooting' = "Start-AIEnhancedTroubleshooting -ServerName 'TEST-SRV.invalid' -WhatIf"
    'Invoke-AIPatternAnalysis'        = "Set-Content -Path 'app.log' -Value '2026-01-01 00:00:00 INFO smoke'; Invoke-AIPatternAnalysis -LogPath (Join-Path (Get-Location).Path 'app.log')"
    'Get-PredictiveInsights'          = "Get-PredictiveInsights -ServerName 'TEST-SRV.invalid' -PythonExecutable (Join-Path (Get-Location).Path 'no-such-python.exe') -TimeoutSeconds 10 -MaxRetries 0"
    'Start-AIRemediationWorkflow'     = "Start-AIRemediationWorkflow -InputData @([pscustomobject]@{ ServerName = 'TEST-SRV.invalid'; Message = 'module-mode smoke' }) -RemediationMode Automatic -LogPath (Join-Path (Get-Location).Path 'workflow.log') -WhatIf"
    'Write-Log'                       = "Write-Log -Message 'module-mode smoke'"
    'New-RetryBlock'                  = "New-RetryBlock -ScriptBlock { 42 } -RetryCount 0 -RetryDelaySeconds 0"
    'Convert-ErrorToObject'           = "try { throw 'smoke' } catch { Convert-ErrorToObject -ErrorRecord `$_ }"
    'Invoke-ErrorHandler'             = "try { throw 'smoke' } catch { Invoke-ErrorHandler -ErrorRecord `$_ -Context 'smoke' }"
    'Test-Connectivity'               = "Test-Connectivity -ServerName 'TEST-SRV.invalid' -Endpoints @{ Local = @{ Host = '127.0.0.1'; Port = 9; Required = `$true } }"
    'Merge-CommonHashtable'           = "Merge-CommonHashtable -Original @{ a = 1 } -Update @{ b = 2 }"
}
