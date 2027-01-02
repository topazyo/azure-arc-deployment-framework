# Start-ArcRemediation as the module runs it, under Set-StrictMode -Version Latest (PR-41: AR-09,
# AR-114). Only the Arc and AMA service restarts are implemented: each runs Restart-Service on the
# target server through Invoke-Command (no -ComputerName for this computer), behind one
# ShouldProcess gate with ConfirmImpact High, and is verified with Get-RemoteServiceStatus. Every
# other issue is reported NotImplemented and changes nothing.
#
# In-process calls always pass -Confirm:$false or -WhatIf, and $ConfirmPreference is 'None' while
# this file runs: CI runs Pester in a pwsh that is not -NonInteractive, where a confirmation prompt
# could stall the run. The approval rows run in a -NonInteractive child process (Invoke-InFramework),
# where a prompt fails at once; there the remote calls are global shims, so nothing reaches a host.
#
# Mocks sit in the module's scope at the remote seams: Invoke-Command, and Get-CimInstance under
# Get-RemoteServiceStatus. Local service cmdlets and a CIM read without -ComputerName throw, so a
# restart or read that falls back to this computer fails the row. Server names are under .invalid.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Remote = 'SRV-01.invalid'
    $script:SavedConfirmPreference = $global:ConfirmPreference
    $global:ConfirmPreference = 'None'

    # A Win32_Service instance as Get-CimInstance returns it.
    function script:New-CimService {
        param([string]$Name = 'himds', [string]$State = 'Running')
        [PSCustomObject]@{ Name = $Name; State = $State; StartMode = 'Auto'; DisplayName = "$Name display" }
    }

    function script:Get-ActionStatuses {
        param($Result)
        @(@($Result.Actions) | ForEach-Object { $_['Status'] })
    }
}

AfterAll {
    $global:ConfirmPreference = $script:SavedConfirmPreference
}

Describe 'Start-ArcRemediation in module mode (AR-09, AR-114)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { }
        Mock Stop-Transcript -ModuleName $m { }
        Mock Invoke-Command -ModuleName $m { }
        Mock Restart-Service -ModuleName $m { throw 'unexpected local Restart-Service' }
        Mock Stop-Service -ModuleName $m { throw 'unexpected local Stop-Service' }
        Mock Start-Service -ModuleName $m { throw 'unexpected local Start-Service' }
        Mock Get-CimInstance -ModuleName $m { throw 'unexpected local CIM read' }
        Mock Get-CimInstance -ModuleName $m -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='himds'" } { New-CimService -Name 'himds' }
        Mock Get-CimInstance -ModuleName $m -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='AzureMonitorAgent'" } { New-CimService -Name 'AzureMonitorAgent' }
        Mock Get-AMAConfig -ModuleName $m { @{ workspaceId = 'ws-1' } }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
    }

    It 'restarts himds on the target server through Invoke-Command for an Arc Service issue given as <Label>' -ForEach @(
        @{ Label = 'a hashtable'; Item = @{ Component = 'Arc Service' } }
        @{ Label = 'an object'; Item = [PSCustomObject]@{ Component = 'Arc Service'; Severity = 'Critical' } }
        @{ Label = 'lower case'; Item = @{ Component = 'arc service' } }
        @{ Label = 'upper case'; Item = [PSCustomObject]@{ Component = 'ARC SERVICE' } }
    ) {
        $result = Start-ArcRemediation -AnalysisResults @(, $Item) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Status | Should -Be 'Success'
        @($result.Actions).Count | Should -Be 1
        $action = @($result.Actions)[0]
        $action['Status'] | Should -Be 'Success'
        $action['Result']['Success'] | Should -BeTrue
        $action['Result']['Status'] | Should -Be 'Completed'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            "$ComputerName" -eq $script:Remote -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -eq 'himds'
        }
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -eq $script:Remote -and $Filter -eq "Name='himds'"
        }
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ServerName -eq $script:Remote }
        Should -Invoke Restart-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Stop-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Start-Service -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'restarts AzureMonitorAgent on the target server for an AMA Service issue' {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'AMA Service' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.Status | Should -Be 'Success'
        Get-ActionStatuses $result | Should -Be @('Success')
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            "$ComputerName" -eq $script:Remote -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -eq 'AzureMonitorAgent'
        }
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -eq $script:Remote -and $Filter -eq "Name='AzureMonitorAgent'"
        }
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ServerName -eq $script:Remote }
        # The AMA restart no longer reads or rewrites the agent's configuration.
        Should -Invoke Get-AMAConfig -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Restart-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Stop-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Start-Service -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'runs Restart-Service -Force for <Service> inside the remote block' -ForEach @(
        @{ Component = 'Arc Service'; Service = 'himds' }
        @{ Component = 'AMA Service'; Service = 'AzureMonitorAgent' }
    ) {
        Mock Invoke-Command -ModuleName $script:ModuleName { & $ScriptBlock @ArgumentList }
        Mock Restart-Service -ModuleName $script:ModuleName { }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = $Component }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        Get-ActionStatuses $result | Should -Be @('Success')
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Restart-Service -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Name -eq $Service -and $Force -and $PesterBoundParameters['ErrorAction'] -eq 'Stop'
        }
        Should -Invoke Stop-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Start-Service -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'restarts once per issue: two Arc Service issues restart himds twice' {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }, @{ Component = 'Arc Service' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        Get-ActionStatuses $result | Should -Be @('Success', 'Success')
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 2 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'himds' }
    }

    It 'restarts on this computer without -ComputerName for <Label>' -ForEach @(
        @{ Label = 'localhost'; Server = 'localhost' }
        @{ Label = 'LOCALHOST'; Server = 'LOCALHOST' }
        @{ Label = '.'; Server = '.' }
        @{ Label = 'its own name'; Server = $env:COMPUTERNAME }
        @{ Label = 'its own name in the other case'; Server = $(if ($env:COMPUTERNAME -ceq $env:COMPUTERNAME.ToLowerInvariant()) { $env:COMPUTERNAME.ToUpperInvariant() } else { $env:COMPUTERNAME.ToLowerInvariant() }) }
    ) {
        if ($Label -eq 'its own name in the other case') {
            # Guards against a name with no letters, where both cases are the same string.
            $Server | Should -Not -BeExactly $env:COMPUTERNAME
        }
        Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { -not $ComputerName } { New-CimService }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName $Server -LogPath $TestDrive -Confirm:$false
        Get-ActionStatuses $result | Should -Be @('Success')
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            -not $ComputerName -and $ArgumentList[0] -eq 'himds'
        }
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { -not $ComputerName -and $Filter -eq "Name='himds'" }
    }

    It 'refuses a blank server name for <Component> without restarting anything' -ForEach @(
        @{ Component = 'Arc Service' }
        @{ Component = 'AMA Service' }
    ) {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = $Component }) -ServerName '   ' -LogPath $TestDrive -Confirm:$false -ErrorAction SilentlyContinue
        $result.Status | Should -Be 'Failed'
        $result.Error.Message | Should -Match 'ServerName'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'does not restart under -WhatIf' {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }, @{ Component = 'AMA Service' }) -ServerName $script:Remote -LogPath $TestDrive -WhatIf
        Get-ActionStatuses $result | Should -Be @('Skipped', 'Skipped')
        @(@($result.Actions) | ForEach-Object { $_['Reason'] }) | Should -Be @('Not approved', 'Not approved')
        @(@($result.Actions) | ForEach-Object { $_['Result']['Status'] }) | Should -Be @('Skipped', 'Skipped')
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'does not restart under -WhatIf even with -AutoApprove' {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName $script:Remote -LogPath $TestDrive -WhatIf -AutoApprove
        Get-ActionStatuses $result | Should -Be @('Skipped')
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'reports NotImplemented for <Label> and restarts nothing' -ForEach @(
        @{ Label = 'a DCR issue'; Item = @{ Component = 'DCR' }; Reason = "'DCR'" }
        @{ Label = 'a Configuration issue'; Item = @{ Component = 'Configuration' }; Reason = "'Configuration'" }
        @{ Label = 'a Connectivity issue'; Item = @{ Component = 'Connectivity' }; Reason = "'Connectivity'" }
        @{ Label = 'a padded component name'; Item = @{ Component = ' Arc Service ' }; Reason = "' Arc Service '" }
        @{ Label = 'two components in one issue'; Item = @{ Component = @('Arc Service', 'AMA Service') }; Reason = "'Arc Service AMA Service'" }
        @{ Label = 'an empty Component'; Item = @{ Component = '' }; Reason = 'no Component' }
        @{ Label = 'a $null Component'; Item = @{ Component = $null }; Reason = 'no Component' }
        @{ Label = 'a hashtable without Component'; Item = @{ Severity = 'Critical' }; Reason = 'no Component' }
        @{ Label = 'an Invoke-ArcAnalysis finding string'; Item = 'Arc:ServiceNotRunning'; Reason = 'no Component' }
        @{ Label = 'an Invoke-TroubleshootingAnalysis Arc issue'; Item = @{ Type = 'Service'; Component = 'ArcAgent'; Severity = 'Critical'; Description = 'Arc agent service (himds) not running'; Details = 'Stopped' }; Reason = "'ArcAgent'" }
        @{ Label = 'an Invoke-TroubleshootingAnalysis AMA issue'; Item = @{ Type = 'Service'; Component = 'AMA'; Severity = 'Critical'; Description = 'AMA service (AzureMonitorAgent) not running'; Details = 'Stopped' }; Reason = "'AMA'" }
        @{ Label = 'the whole troubleshooting analysis object'; Item = [PSCustomObject]@{ Issues = @(@{ Type = 'Service'; Component = 'ArcAgent' }); Recommendations = @() }; Reason = 'no Component' }
        @{ Label = 'an object whose Component is not a remediable one'; Item = [PSCustomObject]@{ Component = 'Arc Heartbeat' }; Reason = "'Arc Heartbeat'" }
    ) {
        $result = Start-ArcRemediation -AnalysisResults @(, $Item) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Get-ActionStatuses $result | Should -Be @('NotImplemented')
        @($result.Actions)[0]['Reason'] | Should -Match ([regex]::Escape($Reason))
        # Final health passed, but an issue was left unremediated.
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'refuses a $null issue when binding its parameters, before doing anything' {
        $err = { Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }, $null) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false } |
            Should -Throw -PassThru
        $err.FullyQualifiedErrorId | Should -Match '^ParameterArgumentValidationErrorNullNotAllowed,'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'reads a missing or empty item as having no Component' {
        InModuleScope $script:ModuleName {
            Get-RemediationComponent -Issue $null | Should -BeNullOrEmpty
            Get-RemediationComponent -Issue '' | Should -BeNullOrEmpty
            Get-RemediationComponent -Issue ([ordered]@{ Component = 'AMA Service' }) | Should -BeExactly 'AMA Service'
        }
    }

    It 'leaves the run PartialSuccess when one issue has no remediation and the other is restarted' {
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }, @{ Component = 'DCR' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        Get-ActionStatuses $result | Should -Be @('Success', 'NotImplemented')
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'leaves the run PartialSuccess when every restart succeeds but final health is <Label>' -ForEach @(
        @{ Label = 'not successful'; Health = [PSCustomObject]@{ Success = $false } }
        @{ Label = '$null'; Health = $null }
        @{ Label = 'a hashtable without Success'; Health = @{ Components = @() } }
        @{ Label = 'an object without Success'; Health = [PSCustomObject]@{ Components = @() } }
        @{ Label = 'Success as the string True'; Health = [PSCustomObject]@{ Success = 'True' } }
    ) {
        Mock Test-DeploymentHealth -ModuleName $script:ModuleName { $Health }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Get-ActionStatuses $result | Should -Be @('Success')
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ServerName -eq $script:Remote }
    }

    It 'fails the run when the final health check throws' {
        Mock Test-DeploymentHealth -ModuleName $script:ModuleName { throw 'health probe failed' }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false -ErrorAction SilentlyContinue -ErrorVariable runErrors
        $result.Status | Should -Be 'Failed'
        $result.Error.Message | Should -Be 'health probe failed'
        @($runErrors).Count | Should -BeGreaterThan 0
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ServerName -eq $script:Remote }
    }

    It 'fails the <Component> action when Invoke-Command reports an error, even if the service then reads Running' -ForEach @(
        @{ Component = 'Arc Service' }
        @{ Component = 'AMA Service' }
    ) {
        Mock Invoke-Command -ModuleName $script:ModuleName {
            # A mock does not honour the caller's -ErrorAction: stop only when the caller asked to.
            if ($PesterBoundParameters['ErrorAction'] -eq 'Stop') { throw 'WinRM cannot complete the operation' }
        }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = $Component }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $action = @($result.Actions)[0]
        $action['Status'] | Should -Be 'Failed'
        $action['Result']['Success'] | Should -BeFalse
        $action['Result']['Error'] | Should -Match 'WinRM cannot complete the operation'
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    # On this computer Invoke-Command runs the block in-process, where its own -ErrorAction Stop does
    # not stop on an error inside the block (probed on pwsh 7.6): Restart-Service must stop itself.
    It 'fails the <Component> action when Restart-Service fails inside the block on this computer' -ForEach @(
        @{ Component = 'Arc Service'; Service = 'himds' }
        @{ Component = 'AMA Service'; Service = 'AzureMonitorAgent' }
    ) {
        Mock Invoke-Command -ModuleName $script:ModuleName { & $ScriptBlock @ArgumentList }
        Mock Restart-Service -ModuleName $script:ModuleName {
            if ($PesterBoundParameters['ErrorAction'] -eq 'Stop') { throw "Service '$Name' cannot be stopped" }
        }
        Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { -not $ComputerName } { New-CimService -Name $Service }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = $Component }) -ServerName 'localhost' -LogPath $TestDrive -Confirm:$false
        $action = @($result.Actions)[0]
        $action['Status'] | Should -Be 'Failed'
        $action['Result']['Error'] | Should -Match 'cannot be stopped'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Restart-Service -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'returns one result for a <Component> restart even when Invoke-Command writes output' -ForEach @(
        @{ Component = 'Arc Service' }
        @{ Component = 'AMA Service' }
    ) {
        Mock Invoke-Command -ModuleName $script:ModuleName { 'noise from the remote session' }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = $Component }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $action = @($result.Actions)[0]
        $action['Result'] | Should -BeOfType [hashtable]
        $action['Result']['Status'] | Should -Be 'Completed'
        $action['Status'] | Should -Be 'Success'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'fails the action when the service <Label> after the restart' -ForEach @(
        @{ Label = 'is StartPending'; Mode = 'state'; State = 'Start Pending'; Expected = "is 'StartPending' after the restart" }
        @{ Label = 'is Stopped'; Mode = 'state'; State = 'Stopped'; Expected = "is 'Stopped' after the restart" }
        @{ Label = 'has no State'; Mode = 'nostate'; State = $null; Expected = "is '' after the restart" }
        @{ Label = 'is not found'; Mode = 'absent'; State = $null; Expected = 'was not found on' }
        @{ Label = 'cannot be read'; Mode = 'throws'; State = $null; Expected = 'RPC server unavailable' }
    ) {
        $filter = { $ComputerName -eq $script:Remote }
        switch ($Mode) {
            'state' { Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter $filter { New-CimService -State $State } }
            'nostate' { Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter $filter { [PSCustomObject]@{ Name = 'himds' } } }
            'absent' { Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter $filter { } }
            'throws' { Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter $filter { throw 'RPC server unavailable' } }
        }
        $result = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Arc Service' }) -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $action = @($result.Actions)[0]
        $action['Status'] | Should -Be 'Failed'
        $action['Result']['Success'] | Should -BeFalse
        $action['Result']['Error'] | Should -Match ([regex]::Escape($Expected))
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ComputerName -eq $script:Remote }
    }

    It 'completes the main path with only the restarts and the health check mocked' {
        $items = @(@{ Component = 'Arc Service' }, @{ Component = 'AMA Service' }, @{ Component = 'DCR' })
        $result = Start-ArcRemediation -AnalysisResults $items -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.PSObject.Properties.Name | Should -Not -Contain 'BackupTaken'
        Get-ActionStatuses $result | Should -Be @('Success', 'Success', 'NotImplemented')
        $result.Status | Should -Be 'PartialSuccess'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Get-AMAConfig -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ServerName -eq $script:Remote }
    }

    It 'records the component, not the raw issue, in the actions and the report' {
        $logPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $item = @{ Component = 'DCR'; Details = 'PR41-MARKER' }
        $result = Start-ArcRemediation -AnalysisResults @($item) -ServerName $script:Remote -LogPath $logPath -Confirm:$false
        @($result.Actions)[0].Keys | Should -Not -Contain 'Issue'
        $reports = @(Get-ChildItem -Path $logPath -Filter 'RemediationReport_*.json')
        $reports.Count | Should -Be 1
        $text = Get-Content -Path $reports[0].FullName -Raw
        $text | Should -Match '"Component":\s*"DCR"'
        $text | Should -Not -Match 'PR41-MARKER'
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

Describe 'Start-ArcRemediation behind the module''s producers (AR-09)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { }
        Mock Stop-Transcript -ModuleName $m { }
        Mock Invoke-Command -ModuleName $m { }
        Mock Restart-Service -ModuleName $m { throw 'unexpected local Restart-Service' }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
        Push-Location $TestDrive
    }
    AfterEach {
        Pop-Location
    }

    It 'reports every Invoke-ArcAnalysis finding as NotImplemented and restarts nothing' {
        $analysis = Invoke-ArcAnalysis -DiagnosticData @{ ServerName = $script:Remote; ArcStatus = @{ ServiceStatus = 'Stopped' } }
        @($analysis.Findings) | Should -Contain 'Arc:ServiceNotRunning'
        $result = Start-ArcRemediation -AnalysisResults $analysis.Findings -ServerName $script:Remote -LogPath $TestDrive -Confirm:$false
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @(Get-ActionStatuses $result | Select-Object -Unique) | Should -Be @('NotImplemented')
        @($result.Actions).Count | Should -Be @($analysis.Findings).Count
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    Context 'Start-ArcTroubleshooter -AutoRemediate' {
        BeforeAll {
            $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
            $env:ARC_DIAG_TESTDATA = $null
            # Start-ArcDiagnostics sets the framework log path global when none is preset: point it
            # into TestDrive and restore the saved VALUE afterwards.
            $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
            $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
            $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'ArcRemediation.Module.log'
        }
        AfterAll {
            $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
            if ($script:HadLogPath) { $global:AzureArcFramework_LogPath = $script:SavedLogPath }
            else { Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue }
        }

        BeforeEach {
            $m = $script:ModuleName
            Mock Get-SystemState -ModuleName $m {
                @{ OS = @{ Version = '10.0.20348'; BuildNumber = '20348' }
                   Hardware = @{ CPU = @{ Name = 'cpu'; NumberOfCores = 4; LoadPercentage = 10 }
                                 Memory = @{ TotalGB = 32; FreeGB = 16 }
                                 Disk = @{ TotalGB = 200; FreeGB = 100; PercentFree = 50 } }
                   Network = @{} }
            }
            Mock Get-RemoteServiceStatus -ModuleName $m -ParameterFilter { $Name -eq 'himds' } { [PSCustomObject]@{ Name = 'himds'; Status = 'Stopped'; StartType = 'Automatic' } }
            Mock Get-RemoteServiceStatus -ModuleName $m { }
            Mock Get-ArcAgentConfig -ModuleName $m { @{ ConfigFound = $false } }
            Mock Get-LastHeartbeat -ModuleName $m { $null }
            Mock Test-ArcConnectivity -ModuleName $m { [PSCustomObject]@{ Success = $true; Endpoints = @{} } }
            Mock Get-ProxyConfiguration -ModuleName $m { @{ ProxyServer = $null } }
            Mock Test-NetworkPaths -ModuleName $m { @() }
            Mock Get-ArcAgentLogs -ModuleName $m { throw 'Get-ArcAgentLogs is not implemented.' }
            Mock Get-SystemLogs -ModuleName $m { throw 'Get-SystemLogs is not implemented.' }
            Mock Get-SecurityLogs -ModuleName $m { throw 'Get-SecurityLogs is not implemented.' }
            Mock Get-ItemProperty -ModuleName $m { throw 'unexpected registry read' }
            Mock Get-NetFirewallRule -ModuleName $m { throw 'unexpected firewall read' }
        }

        It 'hands its analysis to Start-ArcRemediation, which restarts nothing' {
            # Invoke-ArcRemediationWorkflow prefers a Start-IssueRemediation when one exists.
            InModuleScope $script:ModuleName { Get-Command Start-IssueRemediation -ErrorAction SilentlyContinue } | Should -BeNullOrEmpty
            $result = Start-ArcTroubleshooter -ServerName $script:Remote -OutputPath $TestDrive -AutoRemediate -Confirm:$false
            $result.Status | Should -Be 'Completed'
            # The troubleshooter found the stopped himds service ...
            @(@($result.Analysis.Issues) | Where-Object { $_.Type -eq 'Service' -and $_.Component -eq 'ArcAgent' }).Count | Should -Be 1
            # ... and passed its whole analysis object, which names no remediable component.
            @($result.Remediation).Count | Should -Be 1
            $remediation = @($result.Remediation)[0]
            $remediation.PSObject.Properties.Name | Should -Not -Contain 'Error'
            Get-ActionStatuses $remediation | Should -Be @('NotImplemented')
            Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 0 -Exactly
        }
    }
}

# The approval rows run in a -NonInteractive child process, where a confirmation prompt fails at
# once ("NonInteractive mode") instead of waiting. Invoke-Command, Get-CimInstance, the transcript
# cmdlets and Out-File are global shims there (module code finds a global function before the
# cmdlet); the module's own Test-DeploymentHealth and Write-Log are replaced in its scope, so the
# rows depend only on the approval gate. The Invoke-Command shim records each restart's target.
Describe 'Start-ArcRemediation approval in a non-interactive session (AR-09)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\_support\Import-FrameworkModule.ps1')

        $script:Shims = @'
$global:PR41Restarts = @()
function global:Invoke-Command {
    [CmdletBinding()]
    param([string[]]$ComputerName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    $global:PR41Restarts += , ("$ComputerName|" + ($ArgumentList -join ','))
}
function global:Get-CimInstance {
    [CmdletBinding()]
    param([string]$ClassName, [string]$Filter, [string[]]$ComputerName)
    [pscustomobject]@{ Name = 'svc'; State = 'Running'; StartMode = 'Auto' }
}
function global:Start-Transcript { [CmdletBinding()] param([string]$Path) }
function global:Stop-Transcript { [CmdletBinding()] param() }
function global:Out-File { [CmdletBinding()] param([Parameter(Position = 0)][string]$FilePath, [Parameter(ValueFromPipeline)]$InputObject, $Encoding) process { } }
& (Get-Module AzureArcFramework) {
    function script:Test-DeploymentHealth { param([string]$ServerName, [switch]$ValidateAMA) [pscustomobject]@{ Success = $true } }
    function script:Write-Log { param([string]$Message, [string]$Level, [string]$Component) }
}
function global:Write-PR41Summary {
    param([scriptblock]$Call)
    $result = $null; $caught = ''
    try { $result = & $Call } catch { $caught = $_.Exception.Message }
    $statuses = @(); $errors = @()
    if ($null -ne $result) {
        foreach ($a in @($result.Actions)) {
            $statuses += "$($a['Status'])"
            $errors += if ($a.Contains('Result') -and $a['Result'] -is [System.Collections.IDictionary] -and $a['Result'].Contains('Error')) { "$($a['Result']['Error'])" } else { '' }
        }
    }
    [pscustomobject]@{
        Restarts = (@($global:PR41Restarts) -join ';')
        RunStatus = if ($null -ne $result) { "$($result.Status)" } else { '' }
        Statuses = ($statuses -join ';')
        Errors = ($errors -join ';')
        Caught = $caught
    }
}
'@

        function script:Invoke-ApprovalProbe {
            param([string]$Name, [string]$Call)
            $wd = Join-Path $TestDrive "approval-$Name"
            $r = Invoke-InFramework -ScriptText ($script:Shims + "`n" + $Call) -WorkingDirectory $wd -TimeoutSeconds 120
            # Console colour escapes and other control characters would break the NUnit XML.
            $control = '[\x00-\x08\x0B\x0C\x0E-\x1F]'
            $r.Outcome | Should -Be 'Returned' -Because ("$($r.Message) $($r.StdErr)" -replace $control, '?')
            $r.Output | Should -Not -BeNullOrEmpty -Because ("$($r.OutputError)" -replace $control, '?')
            $r.Output | ConvertFrom-Json
        }

        $script:Items = "@(@{ Component = 'Arc Service' }, @{ Component = 'AMA Service' })"
    }

    It 'restarts without asking when -AutoApprove is given' {
        $s = Invoke-ApprovalProbe -Name 'auto' -Call "Write-PR41Summary { Start-ArcRemediation -AnalysisResults $($script:Items) -ServerName 'SRV-01.invalid' -LogPath (Get-Location).Path -AutoApprove }"
        $s.Caught | Should -BeNullOrEmpty
        $s.Restarts | Should -Be 'SRV-01.invalid|himds;SRV-01.invalid|AzureMonitorAgent'
        $s.Statuses | Should -Be 'Success;Success'
        $s.RunStatus | Should -Be 'Success'
    }

    It 'asks for approval before each restart without -AutoApprove' {
        $s = Invoke-ApprovalProbe -Name 'ask' -Call "Write-PR41Summary { Start-ArcRemediation -AnalysisResults $($script:Items) -ServerName 'SRV-01.invalid' -LogPath (Get-Location).Path }"
        $s.Caught | Should -BeNullOrEmpty
        $s.Restarts | Should -BeNullOrEmpty
        $s.Statuses | Should -Be 'Failed;Failed'
        @($s.Errors -split ';') | ForEach-Object { $_ | Should -Match 'NonInteractive' }
        $s.RunStatus | Should -Be 'PartialSuccess'
    }

    It 'still asks when -AutoApprove is given with -Confirm' {
        $s = Invoke-ApprovalProbe -Name 'confirm' -Call "Write-PR41Summary { Start-ArcRemediation -AnalysisResults $($script:Items) -ServerName 'SRV-01.invalid' -LogPath (Get-Location).Path -AutoApprove -Confirm }"
        $s.Caught | Should -BeNullOrEmpty
        $s.Restarts | Should -BeNullOrEmpty
        $s.Statuses | Should -Be 'Failed;Failed'
        @($s.Errors -split ';') | ForEach-Object { $_ | Should -Match 'NonInteractive' }
        $s.RunStatus | Should -Be 'PartialSuccess'
    }

    It 'never asks for an issue it cannot remediate' {
        $s = Invoke-ApprovalProbe -Name 'unknown' -Call "Write-PR41Summary { Start-ArcRemediation -AnalysisResults @(@{ Component = 'DCR' }) -ServerName 'SRV-01.invalid' -LogPath (Get-Location).Path }"
        $s.Caught | Should -BeNullOrEmpty
        $s.Restarts | Should -BeNullOrEmpty
        $s.Statuses | Should -Be 'NotImplemented'
        $s.Errors | Should -BeNullOrEmpty
    }

    It 'asks before a direct <Function> call restarts the service' -ForEach @(
        @{ Function = 'Repair-ArcService' }
        @{ Function = 'Repair-AMAService' }
    ) {
        $call = "`$r = & (Get-Module AzureArcFramework) { param(`$f) & `$f -ServerName 'SRV-01.invalid' } '$Function'; [pscustomobject]@{ Restarts = (@(`$global:PR41Restarts) -join ';'); Status = `"`$(`$r['Status'])`"; Error = `"`$(`$r['Error'])`" }"
        $s = Invoke-ApprovalProbe -Name "direct-$Function" -Call $call
        $s.Restarts | Should -BeNullOrEmpty
        $s.Status | Should -Be 'Failed'
        $s.Error | Should -Match 'NonInteractive'
    }
}
