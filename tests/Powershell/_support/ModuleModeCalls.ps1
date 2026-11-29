# tests/Powershell/_support/ModuleModeCalls.ps1
#
# One representative, host-safe call per AzureArcFramework.psd1 export, run by
# Invoke-InFramework in a fresh module session (AR-85). Calls use -WhatIf where the
# export supports it, write only under the child's working directory (a sandbox),
# and pick arguments that fail fast instead of reaching the network or Azure.

$script:ModuleModeCalls = [ordered]@{
    'Initialize-ArcDeployment'        = "Initialize-ArcDeployment -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroupName 'rg-smoke' -Location 'eastus' -WhatIf"
    'New-ArcDeployment'               = "New-ArcDeployment -ServerName 'TEST-SRV' -ResourceGroupName 'rg-smoke' -SubscriptionId '00000000-0000-0000-0000-000000000000' -Location 'eastus' -TenantId '00000000-0000-0000-0000-000000000000' -WhatIf"
    'Start-ArcTroubleshooter'         = "Start-ArcTroubleshooter -ServerName 'TEST-SRV' -WhatIf"
    'Test-ArcPrerequisites'           = "Test-ArcPrerequisites -ServerName 'localhost'"
    'Deploy-ArcAgent'                 = "Deploy-ArcAgent -ServerName 'TEST-SRV' -WhatIf"
    'Start-ArcDiagnostics'            = "Start-ArcDiagnostics -ServerName 'TEST-SRV' -OutputPath (Join-Path (Get-Location).Path 'diag') -WhatIf"
    'Invoke-ArcAnalysis'              = "Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'TEST-SRV'; Timestamp = (Get-Date) }"
    'Start-ArcRemediation'            = "Start-ArcRemediation -ServerName 'TEST-SRV' -AnalysisResults @([pscustomobject]@{ Category = 'Smoke'; Severity = 'Low' }) -WhatIf"
    'Test-DeploymentHealth'           = "Test-DeploymentHealth -ServerName 'TEST-SRV'"
    'Start-AIEnhancedTroubleshooting' = "Start-AIEnhancedTroubleshooting -ServerName 'TEST-SRV' -WhatIf"
    'Invoke-AIPatternAnalysis'        = "`$null = New-Item -ItemType Directory -Path 'logs' -Force; Invoke-AIPatternAnalysis -LogPath (Join-Path (Get-Location).Path 'logs')"
    'Get-PredictiveInsights'          = "Get-PredictiveInsights -ServerName 'TEST-SRV' -PythonExecutable (Join-Path (Get-Location).Path 'no-such-python.exe') -TimeoutSeconds 10 -MaxRetries 0"
    'Write-Log'                       = "Write-Log -Message 'module-mode smoke'"
    'New-RetryBlock'                  = "New-RetryBlock -ScriptBlock { 42 } -RetryCount 0 -RetryDelaySeconds 0"
    'Convert-ErrorToObject'           = "try { throw 'smoke' } catch { Convert-ErrorToObject -ErrorRecord `$_ }"
    'Invoke-ErrorHandler'             = "try { throw 'smoke' } catch { Invoke-ErrorHandler -ErrorRecord `$_ -Context 'smoke' }"
    'Test-Connectivity'               = "Test-Connectivity -ServerName 'localhost' -TimeoutSeconds 2"
    'Merge-CommonHashtable'           = "Merge-CommonHashtable -Original @{ a = 1 } -Update @{ b = 2 }"
}
