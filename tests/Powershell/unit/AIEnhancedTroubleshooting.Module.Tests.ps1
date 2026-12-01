# Start-AIEnhancedTroubleshooting as the module runs it (AR-10, AR-48, PR-44): under the module's
# StrictMode, rebuilt on the module's working exports. It used to call Initialize-AIComponents
# with an unset $AIConfig, so every run returned Status 'Failed'. Now it runs Get-PredictiveInsights
# (only with -AIModelDirectory), then Start-ArcDiagnostics, then Invoke-ArcAnalysis, then (with
# -AutoRemediate) Start-ArcRemediation, and returns one report object. A producer that fails (a
# throw, a top-level diagnostics Error, an analysis error, a failed or missing remediation report)
# makes the report 'Failed' with the error; a diagnostics section that could not be read becomes an
# analysis finding instead. -AutoRemediate passes the analysis findings
# (strings) and never -AutoApprove: Start-ArcRemediation reports them NotImplemented, so nothing is
# restarted from this export.
#
# Producers are mocked in the module's scope, except where a row names the real one, and the
# server name is under .invalid: nothing here touches the network or the host's services.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Server = 'AI-SRV.invalid'
    $script:ReportKeys = @('ServerName', 'WorkspaceId', 'Status', 'PredictiveInsights', 'Diagnostics', 'Analysis', 'Remediation', 'Error')

    # In-process calls run without a confirmation prompt (CI's pwsh is not -NonInteractive).
    $script:SavedConfirmPreference = $global:ConfirmPreference
    $global:ConfirmPreference = 'None'

    # Test hooks in the producers (AR-67, until PR-45) would replace their real paths.
    $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
    $env:ARC_DIAG_TESTDATA = $null
    $script:SavedAIForceMocks = $env:ARC_AI_FORCE_MOCKS
    $env:ARC_AI_FORCE_MOCKS = $null

    # Start-ArcDiagnostics keeps a preset framework log path; point it into TestDrive. Save the
    # value, not the variable object.
    $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
    $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'AIEnhancedTroubleshooting.Module.log'

    # The shape Start-ArcDiagnostics returns (core/Start-ArcDiagnostics.ps1: a hashtable cast to
    # PSCustomObject; ArcStatus built by Get-DiagnosticServiceState / Invoke-DiagnosticCollector).
    function script:New-DiagnosticsResult {
        param([hashtable]$ArcStatus, [hashtable]$CollectionError)
        $result = [ordered]@{
            Timestamp        = Get-Date
            ServerName       = $script:Server
            SystemState      = @{}
            ArcStatus        = $ArcStatus
            AMAStatus        = @{}
            Connectivity     = @{}
            Logs             = @{}
            DetailedAnalysis = @{}
        }
        if ($PSBoundParameters.ContainsKey('CollectionError')) { $result.Error = $CollectionError }
        [PSCustomObject]$result
    }
}

AfterAll {
    $global:ConfirmPreference = $script:SavedConfirmPreference
    $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
    $env:ARC_AI_FORCE_MOCKS = $script:SavedAIForceMocks
    if ($script:HadLogPath) {
        Set-Variable -Scope Global -Name AzureArcFramework_LogPath -Value $script:SavedLogPath
    }
    else {
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    }
}

Describe 'Start-AIEnhancedTroubleshooting in module mode' {
    BeforeEach {
        $m = $script:ModuleName
        $script:Diag = New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Running'; StartType = 'Automatic' }
        Mock Write-Log -ModuleName $m { }
        Mock Get-PredictiveInsights -ModuleName $m { [PSCustomObject]@{ RiskScore = 0.2; PSServerName = $ServerName } }
        Mock Start-ArcDiagnostics -ModuleName $m { $script:Diag }
        Mock Start-ArcRemediation -ModuleName $m { [PSCustomObject]@{ Status = 'PartialSuccess'; Actions = @() } }
    }

    Context 'the main path (card proof)' {
        It 'completes on the module''s producers without the $AIConfig error' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Status | Should -BeExactly 'Completed'
            $r.Error | Should -BeNullOrEmpty
            "$($r.Error)" | Should -Not -Match 'AIConfig'
            $r.Analysis.Findings | Should -Contain 'Arc:ServiceRunning'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'returns one report with the same keys when it completes' {
            $r = @(Start-AIEnhancedTroubleshooting -ServerName $script:Server)
            $r.Count | Should -Be 1
            $r[0].Status | Should -BeExactly 'Completed'
            @($r[0].PSObject.Properties.Name) | Should -Be $script:ReportKeys
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'returns one report with the same keys when it fails' {
            Mock Get-PredictiveInsights -ModuleName $script:ModuleName { throw 'AI Engine script failed.' }
            $r = @(Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory 'C:\models')
            $r.Count | Should -Be 1
            $r[0].Status | Should -BeExactly 'Failed'
            @($r[0].PSObject.Properties.Name) | Should -Be $script:ReportKeys
            Should -Invoke Get-PredictiveInsights -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'runs diagnostics on the named server, never the local machine' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.ServerName | Should -BeExactly $script:Server
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $ServerName -ceq 'AI-SRV.invalid' -and $WorkspaceId -ceq ''
            }
        }

        It 'passes the workspace to diagnostics' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -WorkspaceId 'ws-1'
            $r.WorkspaceId | Should -BeExactly 'ws-1'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $ServerName -ceq 'AI-SRV.invalid' -and $WorkspaceId -ceq 'ws-1'
            }
        }

        It 'analyses the diagnostics object it collected and reports both' {
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName {
                $script:SeenDiagnostics = $DiagnosticData
                [PSCustomObject]@{ Findings = @('ArcAnalysis:Completed'); Marker = 'analysis' }
            }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            [object]::ReferenceEquals($script:SeenDiagnostics, $script:Diag) | Should -BeTrue
            [object]::ReferenceEquals($r.Diagnostics, $script:Diag) | Should -BeTrue
            $r.Analysis.Marker | Should -BeExactly 'analysis'
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                [object]::ReferenceEquals($DiagnosticData, $script:Diag)
            }
        }

        It 'completes when only the diagnostics report file could not be written' {
            $script:Diag = New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Running'; StartType = 'Automatic' }
            $script:Diag | Add-Member -NotePropertyName Export -NotePropertyValue @{ Status = 'Error'; Message = 'disk full' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Status | Should -BeExactly 'Completed'
            $r.Diagnostics.Export.Status | Should -BeExactly 'Error'
            $r.Analysis.Findings | Should -Contain 'Arc:ServiceRunning'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'reports an Arc service state that could not be read as a finding, not as healthy' {
            $script:Diag = New-DiagnosticsResult -ArcStatus @{ Status = 'Error'; Message = 'CIM down' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Status | Should -BeExactly 'Completed'
            $r.Analysis.Findings | Should -Contain 'Arc:ServiceStatusUnknown'
            $r.Analysis.RiskScore | Should -Be 0.5
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }
    }

    Context 'predictive insights (-AIModelDirectory)' {
        It 'does not call the AI engine without -AIModelDirectory' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.PredictiveInsights | Should -BeNullOrEmpty
            Should -Invoke Get-PredictiveInsights -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'does not call the AI engine for a blank -AIModelDirectory' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory '   '
            $r.Status | Should -BeExactly 'Completed'
            Should -Invoke Get-PredictiveInsights -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'calls the AI engine for the named server and model directory, then runs diagnostics' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory 'C:\models'
            $r.Status | Should -BeExactly 'Completed'
            $r.PredictiveInsights.RiskScore | Should -Be 0.2
            $r.PredictiveInsights.PSServerName | Should -BeExactly 'AI-SRV.invalid'
            Should -Invoke Get-PredictiveInsights -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $ServerName -ceq 'AI-SRV.invalid' -and $AIModelDirectory -ceq 'C:\models'
            }
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'fails and stops when the AI engine fails' {
            Mock Get-PredictiveInsights -ModuleName $script:ModuleName { throw 'AI Engine script failed.' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory 'C:\models'
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'AI Engine script failed.'
            $r.PredictiveInsights | Should -BeNullOrEmpty
            $r.Diagnostics | Should -BeNullOrEmpty
            $r.Analysis | Should -BeNullOrEmpty
            $r.Remediation | Should -BeNullOrEmpty
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'Error' -and $Component -eq 'Start-AIEnhancedTroubleshooting' -and $Message -like '*AI Engine script failed.*'
            }
        }

        It 'still returns the Failed report when the failure cannot be logged' {
            Mock Get-PredictiveInsights -ModuleName $script:ModuleName { throw 'AI Engine script failed.' }
            Mock Write-Log -ModuleName $script:ModuleName { throw 'log boom' }
            $r = @(Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory 'C:\models' -WarningAction SilentlyContinue)
            $r.Count | Should -Be 1
            $r[0].Status | Should -BeExactly 'Failed'
            $r[0].Error | Should -BeExactly 'AI Engine script failed.'
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly
        }
    }

    Context 'diagnostics and analysis failures' {
        It 'fails on a diagnostics error instead of analysing the empty sections' {
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName { throw 'unexpected Invoke-ArcAnalysis call' }
            $script:Diag = New-DiagnosticsResult -ArcStatus @{} -CollectionError @{ Message = 'collector boom'; Time = Get-Date; Details = 'stack' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'Diagnostics failed: collector boom'
            [object]::ReferenceEquals($r.Diagnostics, $script:Diag) | Should -BeTrue
            $r.Analysis | Should -BeNullOrEmpty
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'fails when diagnostics return nothing' {
            $script:Diag = $null
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -Not -BeNullOrEmpty
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'fails when diagnostics return report text instead of an object' {
            $script:Diag = '{"ServerName":"AI-SRV.invalid"}'
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -Match 'DiagnosticData must be'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'fails when the analysis writes an error' {
            # A mock does not honour the caller's -ErrorAction; pass it on when it was given.
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName {
                $errorAction = if ($PesterBoundParameters.ContainsKey('ErrorAction')) { $PesterBoundParameters['ErrorAction'] } else { 'Continue' }
                Write-Error 'analysis boom' -ErrorAction $errorAction
                [PSCustomObject]@{ Findings = @('ArcAnalysis:Completed'); Error = 'analysis boom' }
            }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate -ErrorAction SilentlyContinue
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'analysis boom'
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                "$($PesterBoundParameters['ErrorAction'])" -eq 'Stop'
            }
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'fails when diagnostics throw' {
            Mock Start-ArcDiagnostics -ModuleName $script:ModuleName { throw 'diagnostics boom' }
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName { throw 'unexpected Invoke-ArcAnalysis call' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'diagnostics boom'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 1 -Exactly
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'fails when the module''s analysis fails inside' {
            Mock New-Object -ModuleName $script:ModuleName { throw 'list boom' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -ErrorAction SilentlyContinue
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'list boom'
            Should -Invoke New-Object -ModuleName $script:ModuleName -Times 1 -Exactly
        }
    }

    Context 'remediation (-AutoRemediate)' {
        BeforeEach {
            $script:Diag = New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Stopped'; StartType = 'Automatic' }
        }

        It 'does not remediate without -AutoRemediate' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server
            $r.Remediation | Should -BeNullOrEmpty
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'passes the analysis findings for the named server and never approves a restart' {
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Completed'
            $r.Remediation.Status | Should -BeExactly 'PartialSuccess'
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $ServerName -ceq 'AI-SRV.invalid' -and
                -not $AutoApprove -and
                @($AnalysisResults | Where-Object { $_ -isnot [string] }).Count -eq 0 -and
                ($AnalysisResults -join '|') -ceq 'ArcAnalysis:Completed|Arc:ServiceNotRunning'
            }
        }

        It 'keeps the remediation report and drops the transcript lines' {
            Mock Start-ArcRemediation -ModuleName $script:ModuleName {
                'Transcript started, output file is x.log'
                'Transcript stopped, output file is x.log'
                [PSCustomObject]@{ Status = 'PartialSuccess'; Actions = @() }
            }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Completed'
            @($r.Remediation).Count | Should -Be 1
            $r.Remediation.Status | Should -BeExactly 'PartialSuccess'
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'fails when the remediation fails' {
            Mock Start-ArcRemediation -ModuleName $script:ModuleName {
                [PSCustomObject]@{ Status = 'Failed'; Actions = @(); Error = @{ Message = 'restart boom'; Time = Get-Date; Details = 'stack' } }
            }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'Remediation failed: restart boom'
            $r.Remediation.Status | Should -BeExactly 'Failed'
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'fails when the remediation returns no report' {
            Mock Start-ArcRemediation -ModuleName $script:ModuleName {
                'Transcript started, output file is x.log'
                'Transcript stopped, output file is x.log'
            }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Failed'
            $r.Error | Should -BeExactly 'Remediation returned no report.'
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'fails before remediating when the analysis has no findings' -ForEach @(
            @{ Case = 'no Findings property'; Analysis = [PSCustomObject]@{ RiskScore = 0.1 } }
            @{ Case = 'an empty Findings list'; Analysis = [PSCustomObject]@{ Findings = @(); RiskScore = 0.1 } }
        ) {
            $script:AnalysisResult = $Analysis
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName { $script:AnalysisResult }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate
            $r.Status | Should -BeExactly 'Failed' -Because $Case
            $r.Error | Should -BeExactly 'Analysis returned no findings to remediate.' -Because $Case
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 1 -Exactly
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }
    }

    Context 'parameters and -WhatIf' {
        It 'skips every step under -WhatIf' {
            Mock Invoke-ArcAnalysis -ModuleName $script:ModuleName { throw 'unexpected Invoke-ArcAnalysis call' }
            $r = Start-AIEnhancedTroubleshooting -ServerName $script:Server -AIModelDirectory 'C:\models' -AutoRemediate -WhatIf
            $r.Status | Should -BeExactly 'Skipped'
            $r.Reason | Should -BeExactly 'ShouldProcess declined execution.'
            @($r.PSObject.Properties.Name) | Should -Be @('ServerName', 'WorkspaceId', 'Status', 'Reason')
            Should -Invoke Get-PredictiveInsights -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Invoke-ArcAnalysis -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Start-ArcRemediation -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'requires a server name' {
            # Checked on the parameter: an in-process call without it would prompt.
            $parameter = (Get-Command Start-AIEnhancedTroubleshooting).Parameters['ServerName']
            @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 1
        }

        It 'refuses an empty server name' {
            # ValidateScript runs before the empty-string check of a mandatory parameter.
            $err = { Start-AIEnhancedTroubleshooting -ServerName '' } | Should -Throw -PassThru
            $err.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationError,*'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'refuses a blank server name' {
            $err = { Start-AIEnhancedTroubleshooting -ServerName '   ' } | Should -Throw -PassThru
            $err.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationError,*'
            Should -Invoke Start-ArcDiagnostics -ModuleName $script:ModuleName -Times 0 -Exactly
        }
    }
}

Describe 'Start-AIEnhancedTroubleshooting with the module''s remediation failing under -ErrorAction Stop' {
    # A caller's -ErrorAction Stop reaches the module's functions. Start-ArcRemediation reports its own
    # failure with Write-Error; if that became terminating, its end block (Stop-Transcript and the
    # report file) would be skipped and the run would lose the remediation report.
    BeforeAll {
        $m = $script:ModuleName
        $script:StoppedDiag = New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Stopped'; StartType = 'Automatic' }
        Mock Write-Log -ModuleName $m { }
        Mock Start-ArcDiagnostics -ModuleName $m { $script:StoppedDiag }
        Mock Test-DeploymentHealth -ModuleName $m { throw 'health boom' }
        Mock Invoke-Command -ModuleName $m { throw 'unexpected Invoke-Command' }
        Mock Restart-Service -ModuleName $m { throw 'unexpected Restart-Service' }

        $script:FailDir = Join-Path $TestDrive 'remediation-failure'
        New-Item -ItemType Directory -Path $script:FailDir | Out-Null
        Push-Location -LiteralPath $script:FailDir
        try {
            $script:F = @(Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate -ErrorAction Stop 2>$null)
        }
        finally {
            Pop-Location
        }
    }

    It 'fails with the remediation''s own error and keeps its report' {
        $script:F.Count | Should -Be 1
        $script:F[0].Status | Should -BeExactly 'Failed'
        $script:F[0].Error | Should -BeExactly 'Remediation failed: health boom'
        $script:F[0].Remediation.Status | Should -BeExactly 'Failed'
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Scope Describe -Times 1 -Exactly
    }

    It 'lets the remediation finish: its report file is written after the transcript stops' {
        @(Get-ChildItem -LiteralPath (Join-Path $script:FailDir 'Logs\Remediation') -Filter 'RemediationReport_*.json').Count | Should -Be 1
    }

    It 'stops the remediation transcript' {
        # A transcript still running holds its log open; an exclusive open then fails.
        $log = @(Get-ChildItem -LiteralPath (Join-Path $script:FailDir 'Logs\Remediation') -Filter 'Remediation_*.log')
        $log.Count | Should -Be 1
        { [System.IO.File]::Open($log[0].FullName, 'Open', 'ReadWrite', 'None').Dispose() } | Should -Not -Throw
    }

    AfterAll {
        # When Start-ArcRemediation's end block is skipped (the defect the rows above catch), its
        # transcript keeps running and holds a file in TestDrive, which Pester then cannot remove.
        # Stop it only then, so the defect fails these rows instead of the whole file.
        $reportDir = Join-Path $script:FailDir 'Logs\Remediation'
        if (@(Get-ChildItem -LiteralPath $reportDir -Filter 'RemediationReport_*.json' -ErrorAction SilentlyContinue).Count -eq 0) {
            try { Stop-Transcript | Out-Null } catch { Write-Verbose 'No transcript was running.' }
        }
    }
}

Describe 'Start-AIEnhancedTroubleshooting on the module''s real producers' {
    # Start-ArcDiagnostics, Invoke-ArcAnalysis and Start-ArcRemediation run for real (with the real
    # transcript); only their collectors and remote seams are mocked. Both producers write under the
    # current directory (.\Diagnostics, .\Logs\Remediation), so the run happens in TestDrive.
    BeforeAll {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Get-RemoteServiceStatus -ModuleName $m { throw "unexpected service query: $Name on $ServerName" }
        Mock Get-RemoteServiceStatus -ModuleName $m -ParameterFilter { $ServerName -ceq 'AI-SRV.invalid' -and $Name -eq 'himds' } {
            [PSCustomObject]@{ Name = 'himds'; Status = 'Stopped'; StartType = 'Automatic' }
        }
        Mock Get-SystemState -ModuleName $m { @{ OS = @{ Version = '10.0.20348' } } }
        Mock Get-ArcAgentConfig -ModuleName $m { @{ ServerName = $ServerName; ConfigFound = $false } }
        Mock Get-LastHeartbeat -ModuleName $m { [datetime]'2026-01-02T03:04:05' }
        Mock Test-ArcConnectivity -ModuleName $m { @{ Success = $true } }
        Mock Get-ProxyConfiguration -ModuleName $m { @{ ProxyServer = $null } }
        Mock Test-NetworkPaths -ModuleName $m { @() }
        Mock Get-ArcAgentLogs -ModuleName $m { throw 'Get-ArcAgentLogs is not implemented.' }
        Mock Get-SystemLogs -ModuleName $m { throw 'Get-SystemLogs is not implemented.' }
        Mock Get-SecurityLogs -ModuleName $m { throw 'Get-SecurityLogs is not implemented.' }
        Mock Test-DeploymentHealth -ModuleName $m { [PSCustomObject]@{ Success = $true } }
        Mock Invoke-Command -ModuleName $m { throw 'unexpected Invoke-Command' }
        Mock Restart-Service -ModuleName $m { throw 'unexpected Restart-Service' }

        $script:RunDir = Join-Path $TestDrive 'real-chain'
        New-Item -ItemType Directory -Path $script:RunDir | Out-Null
        Push-Location -LiteralPath $script:RunDir
        try {
            $script:R = @(Start-AIEnhancedTroubleshooting -ServerName $script:Server -AutoRemediate)
        }
        finally {
            Pop-Location
        }
    }

    It 'completes and finds the stopped Arc service' {
        $script:R.Count | Should -Be 1
        $script:R[0].Status | Should -BeExactly 'Completed'
        $script:R[0].Error | Should -BeNullOrEmpty
        $script:R[0].Diagnostics.ArcStatus.ServiceStatus | Should -BeExactly 'Stopped'
        $script:R[0].Analysis.Findings | Should -Contain 'Arc:ServiceNotRunning'
        # The run happened in BeforeAll: count the Describe's calls, not this It's.
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Scope Describe -Times 1 -Exactly -ParameterFilter {
            $ServerName -ceq 'AI-SRV.invalid' -and $Name -eq 'himds'
        }
    }

    It 'keeps one remediation report with one NotImplemented action per finding and restarts nothing' {
        $remediation = @($script:R[0].Remediation)
        $remediation.Count | Should -Be 1
        $remediation[0].Status | Should -BeExactly 'PartialSuccess'
        $findings = @($script:R[0].Analysis.Findings)
        $actions = @($remediation[0].Actions)
        $actions.Count | Should -Be $findings.Count
        @($actions | ForEach-Object { $_['Status'] }) | Should -Be @($findings | ForEach-Object { 'NotImplemented' })
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Scope Describe -Times 0 -Exactly
        Should -Invoke Restart-Service -ModuleName $script:ModuleName -Scope Describe -Times 0 -Exactly
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Scope Describe -Times 1 -Exactly
    }

    It 'leaves the diagnostics and remediation files under the current directory' {
        @(Get-ChildItem -LiteralPath (Join-Path $script:RunDir 'Diagnostics') -Filter 'ArcDiagnostics_*.json').Count | Should -Be 1
        @(Get-ChildItem -LiteralPath (Join-Path $script:RunDir 'Logs\Remediation') -Filter 'RemediationReport_*.json').Count | Should -Be 1
    }
}

Describe 'The removed AI initialization chain (AR-48)' {
    It 'is no longer in the module' {
        # Other test files leave global stubs of some of these names (AI.Coverage.Tests.ps1 installs
        # Get-AIInsights), and InModuleScope falls through to them: assert that the module owns none.
        InModuleScope $script:ModuleName {
            foreach ($name in 'Initialize-AIComponents', 'Initialize-AIEngine', 'Initialize-PredictionEngine',
                'Initialize-PatternRecognition', 'Initialize-AnomalyDetection', 'Get-ServerTelemetry', 'Get-AIInsights') {
                $command = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
                if ($null -ne $command) {
                    "$($command.ModuleName)" | Should -Not -Be 'AzureArcFramework' -Because "$name was removed from the module"
                    "$($command.ScriptBlock.File)" | Should -Not -BeLike '*\AI\Initialize-AI*' -Because "$name was removed from the module"
                }
            }
        }
    }

    It 'resolves Find-DiagnosticPattern to its own script, not the removed shadow' {
        InModuleScope $script:ModuleName {
            $command = Get-Command -Name 'Find-DiagnosticPattern' -CommandType Function
            $command.ScriptBlock.File | Should -BeLike '*\AI\Find-DiagnosticPattern.ps1'
        }
    }
}
