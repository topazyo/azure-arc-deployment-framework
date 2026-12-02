# Each orchestration export emits exactly one object (PR-43, AR-55), in module mode under
# Set-StrictMode -Version Latest as shipped.
#
# Deploy-ArcAgent returned its state from process{} on three early-exit paths and again from
# end{}, so a caller under -ErrorAction SilentlyContinue, Continue or Ignore got two objects.
# Start-ArcRemediation and Start-ArcTroubleshooter emitted the 'Transcript started/stopped'
# lines of Start-Transcript and Stop-Transcript before their report, and the troubleshooter
# stored Start-ArcRemediation's lines in its Remediation field and its report on disk.
#
# The transcript rows mock Start-/Stop-Transcript with mocks that emit those lines, as the
# cmdlets do (Describes 2 and 4); one row per function runs the real cmdlets into TestDrive
# (Describes 3 and 5). Every call passes -Confirm:$false, and no row reaches a restart.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Server = 'SRV-01.invalid'

    # Deploy-ArcAgent sets the framework log path global when none is set: point it into
    # TestDrive and restore the saved VALUE afterwards.
    $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
    $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'PipelineOutput.log'

    function script:Get-TypeName {
        param($Value)
        if ($null -eq $Value) { return '<null>' }
        $Value.GetType().FullName
    }
}

AfterAll {
    if ($script:HadLogPath) { $global:AzureArcFramework_LogPath = $script:SavedLogPath }
    else { Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue }
}

Describe 'Deploy-ArcAgent emits one result (AR-55)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Test-ArcPrerequisites -ModuleName $m { @{ Success = $true; Checks = @() } }
        Mock Backup-ArcConfiguration -ModuleName $m { @{ Path = 'backup-path' } }
        Mock Restore-ArcConfiguration -ModuleName $m { $true }
        Mock Install-ArcAgentInternal -ModuleName $m { @{ Success = $true } }
        Mock Install-AMAExtension -ModuleName $m { @{ Success = $true } }
        Mock Set-DataCollectionRules -ModuleName $m { @{ Status = 'Success'; Changes = @() } }
        Mock Test-DeploymentHealth -ModuleName $m { @{ Success = $true } }
    }

    It 'emits one Failed result for -DeployAMA without a workspace ID under -ErrorAction <EA>' -ForEach @(
        @{ EA = 'SilentlyContinue' }
        @{ EA = 'Continue' }
        @{ EA = 'Ignore' }
    ) {
        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ErrorAction $EA -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly 'WorkspaceId is required for AMA deployment'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'emits one Failed result when the prerequisite check throws under -ErrorAction <EA>' -ForEach @(
        @{ EA = 'SilentlyContinue' }
        @{ EA = 'Continue' }
        @{ EA = 'Ignore' }
    ) {
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { throw 'prereq boom' }

        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -ErrorAction $EA -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly 'prereq boom'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'emits one Failed result when the prerequisites are not met under -ErrorAction <EA>' -ForEach @(
        @{ EA = 'SilentlyContinue' }
        @{ EA = 'Continue' }
        @{ EA = 'Ignore' }
    ) {
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { @{ Success = $false; Error = 'missing dependency' } }

        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -ErrorAction $EA -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly 'missing dependency'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    # The module's StrictMode makes .Success on these shapes throw into the outer catch, which
    # emitted one result before this change too; the row pins that it still fails closed.
    It 'emits one Failed result when the prerequisite check returns <Shape>' -ForEach @(
        @{ Shape = 'nothing' }
        @{ Shape = 'an empty table' }
    ) {
        if ($Shape -eq 'nothing') { Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { } }
        else { Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { @{} } }

        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -ErrorAction SilentlyContinue -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'still throws and emits nothing when the prerequisite check throws without -ErrorAction' {
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { throw 'prereq boom' }

        # Collect through the pipeline: an assignment would be lost with the throw, so it could
        # not show an object emitted before it.
        $script:Emitted = @()
        { Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -Confirm:$false 2>$null | ForEach-Object { $script:Emitted += , $_ } } |
            Should -Throw -ExpectedMessage 'prereq boom'
        $script:Emitted.Count | Should -Be 0
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'emits one Success result when the deployment completes' {
        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'emits one Failed result when the Arc install fails without a rethrow' {
        Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $false; Error = 'install no' } }

        $out = @(Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -Confirm:$false -WarningAction SilentlyContinue)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly 'Arc deployment failed: install no'
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Backup-ArcConfiguration -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Restore-ArcConfiguration -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Start-ArcRemediation emits only its report (AR-55)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { "Transcript started, output file is $Path" }
        Mock Stop-Transcript -ModuleName $m { 'Transcript stopped, output file is x.log' }
        Mock Invoke-Command -ModuleName $m { throw 'unexpected restart' }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
    }

    It 'emits only the report when its transcript cmdlets emit status lines' {
        $out = @(Start-ArcRemediation -AnalysisResults @(@{ Component = 'Other' }) -ServerName $script:Server -LogPath $TestDrive -Confirm:$false)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'PartialSuccess'
        Should -Invoke Start-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Stop-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'emits only the Failed report when the health check throws' {
        Mock Test-DeploymentHealth -ModuleName $script:ModuleName { throw 'health boom' }

        $out = @(Start-ArcRemediation -AnalysisResults @(@{ Component = 'Other' }) -ServerName $script:Server -LogPath $TestDrive -Confirm:$false -ErrorAction SilentlyContinue)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error['Message'] | Should -BeExactly 'health boom'
        Should -Invoke Start-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Stop-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

Describe 'Start-ArcRemediation with a real transcript (AR-55)' {
    BeforeAll {
        $script:RemReal = Join-Path $TestDrive 'rem-real'
    }
    AfterAll {
        # No plant skips Stop-Transcript; this is defensive. Only a transcript this function
        # started and did not stop (a log without its end footer) is released, so an enclosing
        # transcript is never stopped by mistake.
        $log = @(Get-ChildItem -Path $script:RemReal -Filter 'Remediation_*.log' -ErrorAction SilentlyContinue)
        if ($log.Count -eq 1 -and -not (Select-String -LiteralPath $log[0].FullName -Pattern 'PowerShell transcript end' -SimpleMatch -Quiet)) {
            Stop-Transcript -ErrorAction SilentlyContinue | Out-Null
        }
    }
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Invoke-Command -ModuleName $m { throw 'unexpected restart' }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
    }

    It 'emits only the report and writes its transcript' {
        $out = @(Start-ArcRemediation -AnalysisResults @(@{ Component = 'Other' }) -ServerName $script:Server -LogPath $script:RemReal -Confirm:$false)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'PartialSuccess'
        # Positive control: the real Start-Transcript ran (no leaked stub or mock replaced it).
        @(Get-ChildItem -Path $script:RemReal -Filter 'Remediation_*.log').Count | Should -Be 1
        @(Get-ChildItem -Path $script:RemReal -Filter 'RemediationReport_*.json').Count | Should -Be 1
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

Describe 'Start-ArcTroubleshooter emits only its session (AR-55)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { "Transcript started, output file is $Path" }
        Mock Stop-Transcript -ModuleName $m { 'Transcript stopped, output file is x.log' }
        Mock Invoke-Command -ModuleName $m { throw 'unexpected restart' }
        Mock Get-SystemState -ModuleName $m { @{ OS = @{ Version = '10.0.20348' } } }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $m { @{ ArcStatus = @{ ServiceStatus = 'Running' } } }
        Mock Test-ConfigurationDrift -ModuleName $m { @{ Status = 'NoDrift' } }
        Mock Invoke-ArcTroubleshootingAnalysis -ModuleName $m {
            [PSCustomObject]@{ Issues = @([PSCustomObject]@{ Component = 'Other'; Type = 'Probe' }) }
        }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }

        # Start-ArcRemediation (reached by -AutoRemediate) logs under the relative .\Logs\Remediation.
        $script:Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        Push-Location $script:Work
    }
    AfterEach {
        Pop-Location
    }

    It 'emits only the session when its transcript cmdlets emit status lines' {
        $out = @(Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $script:Work -Confirm:$false)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'Completed'
        Should -Invoke Start-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Stop-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-SystemState -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-ConfigurationDrift -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Invoke-ArcTroubleshootingAnalysis -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'emits only the Failed session when a collector throws' {
        Mock Get-SystemState -ModuleName $script:ModuleName { throw 'state boom' }

        $out = @(Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $script:Work -Confirm:$false)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error['Message'] | Should -BeExactly 'state boom'
        Should -Invoke Start-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Stop-Transcript -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-SystemState -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'keeps one remediation report and no transcript line from -AutoRemediate' {
        # Invoke-ArcRemediationWorkflow prefers a Start-IssueRemediation when one exists, and the
        # report on disk takes New-TroubleshootingReport's shape when that exists.
        InModuleScope $script:ModuleName { Get-Command Start-IssueRemediation -ErrorAction SilentlyContinue } | Should -BeNullOrEmpty
        InModuleScope $script:ModuleName { Get-Command New-TroubleshootingReport -ErrorAction SilentlyContinue } | Should -BeNullOrEmpty

        $out = @(Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $script:Work -AutoRemediate -Confirm:$false)
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Completed'

        # The report on disk is checked before the Remediation count, so that a transcript line
        # that reaches the remediation output fails here, on the file.
        $reports = @(Get-ChildItem -Path $script:Work -Filter 'TroubleshootingReport_*.json')
        $reports.Count | Should -Be 1
        $text = Get-Content -Path $reports[0].FullName -Raw
        # Positive control: the remediation reached the report on disk.
        $text | Should -Match 'NotImplemented'
        $text | Should -Not -Match 'Transcript (started|stopped)'
        @(Get-ChildItem -Path (Join-Path $script:Work 'Logs\Remediation') -Filter 'RemediationReport_*.json').Count | Should -Be 1

        $remediation = @($out[0].Remediation)
        $remediation.Count | Should -Be 1
        Get-TypeName $remediation[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $remediation[0].Status | Should -BeExactly 'PartialSuccess'

        # One transcript and health check for the troubleshooter, one for the remediation it ran.
        Should -Invoke Start-Transcript -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Stop-Transcript -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Invoke-ArcTroubleshootingAnalysis -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Start-ArcTroubleshooter with a real transcript (AR-55)' {
    BeforeAll {
        $script:TsReal = Join-Path $TestDrive 'ts-real'
        New-Item -ItemType Directory -Path $script:TsReal | Out-Null
    }
    AfterAll {
        # No plant skips Stop-Transcript; this is defensive. Only a transcript this function
        # started and did not stop (a log without its end footer) is released, so an enclosing
        # transcript is never stopped by mistake.
        $log = @(Get-ChildItem -Path $script:TsReal -Filter 'ArcTroubleshooting_*.log' -ErrorAction SilentlyContinue)
        if ($log.Count -eq 1 -and -not (Select-String -LiteralPath $log[0].FullName -Pattern 'PowerShell transcript end' -SimpleMatch -Quiet)) {
            Stop-Transcript -ErrorAction SilentlyContinue | Out-Null
        }
    }
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Get-SystemState -ModuleName $m { @{ OS = @{ Version = '10.0.20348' } } }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $m { @{ ArcStatus = @{ ServiceStatus = 'Running' } } }
        Mock Test-ConfigurationDrift -ModuleName $m { @{ Status = 'NoDrift' } }
        Mock Invoke-ArcTroubleshootingAnalysis -ModuleName $m { [PSCustomObject]@{ Issues = @() } }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
    }

    It 'emits only the session and writes its transcript' {
        $out = @(Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $script:TsReal -Confirm:$false)
        $out.Count | Should -Be 1
        Get-TypeName $out[0] | Should -BeExactly 'System.Management.Automation.PSCustomObject'
        $out[0].Status | Should -BeExactly 'Completed'
        # Positive control: the real Start-Transcript ran (no leaked stub or mock replaced it).
        @(Get-ChildItem -Path $script:TsReal -Filter 'ArcTroubleshooting_*.log').Count | Should -Be 1
        @(Get-ChildItem -Path $script:TsReal -Filter 'TroubleshootingReport_*.json').Count | Should -Be 1
        Should -Invoke Get-SystemState -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}
