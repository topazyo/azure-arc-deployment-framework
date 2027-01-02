# Test-ArcPrerequisites and its helpers in module mode, with only their external collectors
# mocked (AR-32 by PR-25, AR-06 by PR-33). Get-WmiObject, Invoke-Command, Test-NetConnection
# and Write-Log are mocked. The module's own helpers (Test-TLSConfiguration,
# Test-LAWorkspace, Test-OSCompatibility) are never mocked here, so each result shows what
# the exported command really does.
#
# Test-TLSConfiguration reads the registry through Invoke-Command, which a mock cannot run.
# The rows under 'its remote registry read' therefore run the real remote script block
# against a temporary HKCU tree, and the other TLS rows feed the reading it would return.
# The rows under 'its remote registry read over remoting' send the module's own call over
# real remoting to Windows PowerShell 5.1 sessions, one of them in ConstrainedLanguage
# (New-Ps51Session in that Describe).
#
# Earlier test files leave global functions named like the helpers (some return
# Success=$true). BeforeAll takes those globals out of the global function table before
# importing the module (tests/Powershell/_support/LeakedGlobalFunctions.ps1), and AfterAll
# puts them back.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:Server = 'TEST-SRV.invalid'
    $script:WorkspaceId = '11111111-2222-3333-4444-555555555555'
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\Powershell'))

    $script:SavedEnv = @{}
    foreach ($name in 'ARC_PREREQ_TESTDATA', 'ARC_PREREQ_FAILFAST', 'ARC_PREREQ_DEBUG') {
        $script:SavedEnv[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }

    . (Join-Path $PSScriptRoot '..\_support\LeakedGlobalFunctions.ps1')
    $script:SavedGlobals = @{}
    Remove-LeakedGlobalFunction -Name 'Test-TLSConfiguration', 'Test-LAWorkspace', 'Test-OSCompatibility', 'Test-NetConnection', 'Invoke-Command', 'Get-WmiObject' -SavedTo $script:SavedGlobals

    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force

    # The host may have no Get-WmiObject (pwsh 7). Give the module a throwing stub with the
    # parameters Test-ArcPrerequisites passes, so the rows can mock it; AfterAll removes it.
    InModuleScope $script:ModuleName {
        function script:Get-WmiObject {
            [CmdletBinding()]
            param([Parameter(Position = 0)][string]$Class, [string]$ComputerName, [string]$Filter)
            throw 'Get-WmiObject test stub: mock it.'
        }
    }

    # The object the remote registry read returns, with the properties remoting adds. Values
    # not given are unset (no value, no kind); the .NET values default to the DWORD 1.
    function script:New-TlsReading {
        param(
            $Enabled = $null, $EnabledKind = $null,
            $DisabledByDefault = $null, $DisabledByDefaultKind = $null,
            $SchUseStrongCrypto = 1, $SchUseStrongCryptoKind = 'DWord',
            $SystemDefaultTlsVersions = 1, $SystemDefaultTlsVersionsKind = 'DWord'
        )
        [pscustomobject]@{
            Enabled                      = $Enabled
            EnabledKind                  = $EnabledKind
            DisabledByDefault            = $DisabledByDefault
            DisabledByDefaultKind        = $DisabledByDefaultKind
            SchUseStrongCrypto           = $SchUseStrongCrypto
            SchUseStrongCryptoKind       = $SchUseStrongCryptoKind
            SystemDefaultTlsVersions     = $SystemDefaultTlsVersions
            SystemDefaultTlsVersionsKind = $SystemDefaultTlsVersionsKind
            PSComputerName               = 'TEST-SRV.invalid'
            RunspaceId                   = [guid]'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
            PSShowComputerName           = $true
        }
    }

    # The Write-Error a remoting cmdlet gives, honouring the caller's -ErrorAction as the cmdlet would.
    function script:Get-MockErrorAction {
        param($Bound)
        if ($Bound.ContainsKey('ErrorAction')) { $Bound['ErrorAction'] } else { 'Continue' }
    }

    $script:TlsCall = { $ComputerName -eq 'TEST-SRV.invalid' -and "$ScriptBlock" -match 'SchannelKey' }
    $script:PsCall = { $ComputerName -eq 'TEST-SRV.invalid' -and "$ScriptBlock" -match 'PSVersionTable' }
    $script:Healthy = New-TlsReading
}

AfterAll {
    # Restore first, so a failure below cannot leak the cleared state into later files.
    foreach ($name in $script:SavedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $script:SavedEnv[$name])
    }
    # $script:SavedGlobals is set only once the helper is loaded.
    if ($null -ne $script:SavedGlobals) {
        Restore-LeakedGlobalFunction -Saved $script:SavedGlobals
    }

    InModuleScope $script:ModuleName { Remove-Item -Path Function:\Get-WmiObject }
    $left = InModuleScope $script:ModuleName {
        Get-Command Get-WmiObject -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { "$($_.ScriptBlock)" -match 'test stub: mock it' }
    }
    if ($left) { throw 'The module-scoped Get-WmiObject stub was not removed.' }
}

Describe 'Test-ArcPrerequisites in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Get-WmiObject -ModuleName $script:ModuleName {
            switch ($Class) {
                'Win32_OperatingSystem' {
                    [pscustomobject]@{ Version = '10.0.17763'; BuildNumber = '17763'; OSArchitecture = '64-bit'; Caption = 'Microsoft Windows Server 2019' }
                }
                'Win32_LogicalDisk' { [pscustomobject]@{ FreeSpace = 10GB } }
                default { throw "unexpected Get-WmiObject class '$Class'" }
            }
        }
        # Any other remote call must be mocked by its row.
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:PsCall { [version]'5.1' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Healthy }
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
        }
    }

    It 'resolves the prerequisite helpers from their core files, not from test globals or psm1 stubs' {
        $commands = @(InModuleScope $script:ModuleName {
            foreach ($name in 'Test-TLSConfiguration', 'Test-LAWorkspace', 'Test-OSCompatibility') {
                $command = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    Name   = $name
                    Module = if ($command -and $command.Module) { $command.Module.Name } else { '' }
                    File   = if ($command) { [string]$command.ScriptBlock.File } else { '' }
                }
            }
        })
        $commands.Count | Should -Be 3
        $expected = @{
            'Test-TLSConfiguration' = Join-Path $script:SrcRoot 'core\Test-TLSConfiguration.ps1'
            'Test-LAWorkspace'      = Join-Path $script:SrcRoot 'core\Test-LAWorkspace.ps1'
            'Test-OSCompatibility'  = Join-Path $script:SrcRoot 'core\Invoke-TroubleshootingAnalysis.ps1'
        }
        foreach ($command in $commands) {
            "$($command.Name) in [$($command.Module)]" | Should -Be "$($command.Name) in [$script:ModuleName]"
            "$($command.Name) from $($command.File)" | Should -Be "$($command.Name) from $($expected[$command.Name])"
        }
    }

    It 'runs with none of the six guarded names left as a test-file global function' {
        # Its own list, so dropping a name from the BeforeAll call shows here when an earlier test file
        # left that name. A leftover is a global
        # function that belongs to no module, or one defined in a file under tests\.
        $view = Microsoft.PowerShell.Core\New-Module -ScriptBlock { } -Function @()
        $left = foreach ($guarded in 'Test-TLSConfiguration', 'Test-LAWorkspace', 'Test-OSCompatibility', 'Test-NetConnection', 'Invoke-Command', 'Get-WmiObject') {
            $function = & $view {
                param($n)
                Microsoft.PowerShell.Management\Get-Item -LiteralPath "Function:\$n" -ErrorAction SilentlyContinue
            } $guarded
            if ($function -and ($null -eq $function.Module -or [string]$function.ScriptBlock.File -match '[\\/]tests[\\/]')) { $guarded }
        }
        (@($left) -join ', ') | Should -BeExactly ''
    }

    It 'reads the operating system from the WMI collector on the target server' {
        $env:ARC_PREREQ_TESTDATA | Should -BeNullOrEmpty

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $os = @($result.Checks | Where-Object { $_.Component -eq 'OperatingSystem' })
        $os.Count | Should -Be 1
        $os[0].Status | Should -BeTrue
        $os[0].Details | Should -Be 'Microsoft Windows Server 2019'
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Class -eq 'Win32_OperatingSystem' -and $ComputerName -eq 'TEST-SRV.invalid'
        }
    }

    It 'probes the PowerShell version on the target server' {
        $result = Test-ArcPrerequisites -ServerName $script:Server

        $ps = @($result.Checks | Where-Object { $_.Component -eq 'PowerShell' })
        $ps.Count | Should -Be 1
        $ps[0].Status | Should -BeTrue
        $ps[0].Details | Should -Be 'Version 5.1'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:PsCall
    }

    It 'reports a failed WMI query as a failed OS check and goes on' {
        Mock Get-WmiObject -ModuleName $script:ModuleName -ParameterFilter { $Class -eq 'Win32_OperatingSystem' } { throw 'WMI unavailable' }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $os = @($result.Checks | Where-Object { $_.Component -eq 'OperatingSystem' })
        $os.Count | Should -Be 1
        $os[0].Status | Should -BeFalse
        $os[0].Details | Should -Match 'Version not detected'
        "$($result.Error)" | Should -Not -Match 'WMI unavailable'
        @($result.Checks | Where-Object { $_.Component -eq 'PowerShell' }).Count | Should -Be 1
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Class -eq 'Win32_OperatingSystem'
        }
    }

    It 'passes every prerequisite on a healthy server' {
        $result = Test-ArcPrerequisites -ServerName $script:Server

        $result.Success | Should -BeTrue
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @($result.Checks).Count | Should -Be 6
        @($result.Checks | Where-Object { $_.Status -ne $true }).Count | Should -Be 0
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter {
            $ComputerName -like '*.opinsights.azure.com'
        }
    }

    It 'passes every prerequisite, including the workspace, on a healthy server' {
        $result = Test-ArcPrerequisites -ServerName $script:Server -WorkspaceId $script:WorkspaceId

        $result.Success | Should -BeTrue
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @($result.Checks).Count | Should -Be 7
        @($result.Checks | Where-Object { $_.Status -ne $true }).Count | Should -Be 0
        $la = @($result.Checks | Where-Object { $_.Component -eq 'LogAnalytics' })
        $la.Count | Should -Be 1
        $la[0].Details | Should -BeExactly 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com reachable on port 443'
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -ceq '11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com' -and $Port -eq 443
        }
    }

    # The card's proof row: SchUseStrongCrypto=0 fails the TLS prerequisite.
    It 'fails the TLS prerequisite when SchUseStrongCrypto is 0, and still runs the other checks' {
        $script:Reading = New-TlsReading -SchUseStrongCrypto 0
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Reading }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $result.Success | Should -BeFalse
        $tls = @($result.Checks | Where-Object { $_.Component -eq 'TLS' })
        $tls.Count | Should -Be 1
        $tls[0].Status | Should -BeFalse
        $tls[0].Details | Should -Match 'SchUseStrongCrypto: 0 \(DWord\), expected the DWORD 1'
        @($result.Checks).Count | Should -Be 6
        $result.Error | Should -BeExactly 'Required prerequisite checks failed: TLS'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'names every failed required check, in check order' {
        $script:Reading = New-TlsReading -SchUseStrongCrypto 0
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Reading }
        Mock Get-WmiObject -ModuleName $script:ModuleName -ParameterFilter { $Class -eq 'Win32_OperatingSystem' } { throw 'WMI unavailable' }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $result.Error | Should -BeExactly 'Required prerequisite checks failed: OperatingSystem, TLS'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'fails the workspace prerequisite for a malformed workspace ID without probing it' {
        $result = Test-ArcPrerequisites -ServerName $script:Server -WorkspaceId 'not-a-guid'

        $la = @($result.Checks | Where-Object { $_.Component -eq 'LogAnalytics' })
        $la.Count | Should -Be 1
        $la[0].Status | Should -BeFalse
        $result.Success | Should -BeFalse
        $result.Error | Should -BeExactly 'Required prerequisite checks failed: LogAnalytics'
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter {
            $ComputerName -like '*.opinsights.azure.com'
        }
    }

    # Current behaviour, not a goal: before PR-33 no module-mode call reached the network
    # checks, which read TcpTestSucceeded under StrictMode (residual, new at this PR).
    It 'fails closed when a network check returns nothing' {
        Mock Test-NetConnection -ModuleName $script:ModuleName { }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $result.Success | Should -BeFalse
        "$($result.Error)" | Should -Match 'TcpTestSucceeded'
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'does not call the unimplemented Test-TLSConfiguration stub' {
        $result = Test-ArcPrerequisites -ServerName $script:Server
        "$($result.Error)" | Should -Not -Match 'Test-TLSConfiguration is not implemented'
    }

    # Absence of the message alone is not proof the workspace check ran: the positive rows
    # above check every check present and passing, with and without -WorkspaceId.
    It 'checks a workspace without the unimplemented prerequisite stubs' {
        $result = Test-ArcPrerequisites -ServerName $script:Server -WorkspaceId $script:WorkspaceId
        "$($result.Error)" | Should -Not -Match 'Test-(TLSConfiguration|LAWorkspace) is not implemented'
    }

    It 'reports an unreachable PowerShell probe without a property error' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:PsCall { }

        $result = Test-ArcPrerequisites -ServerName $script:Server
        "$($result.Error)" | Should -Not -Match "property 'Major' cannot be found"
        $ps = @($result.Checks | Where-Object { $_.Component -eq 'PowerShell' })
        $ps.Count | Should -Be 1
        $ps[0].Status | Should -BeFalse
        $ps[0].Details | Should -BeExactly 'Version not detected'
        @($result.Checks | Where-Object { $_.Component -eq 'TLS' }).Count | Should -Be 1
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:PsCall
    }

    It 'judges a PowerShell probe that returns <Case>' -ForEach @(
        @{ Case = 'an error'; Status = $false; Details = 'Version not detected' }
        @{ Case = 'an explicit null'; Status = $false; Details = 'Version not detected' }
        @{ Case = 'a version string'; Status = $false; Details = 'Version not detected' }
        @{ Case = 'version 4.0'; Status = $false; Details = 'Version 4.0' }
        @{ Case = 'version 5.0'; Status = $true; Details = 'Version 5.0' }
        @{ Case = 'two versions'; Status = $true; Details = 'Version 5.1' }
    ) {
        $script:PsCase = $Case
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:PsCall {
            switch ($script:PsCase) {
                'an error' { Write-Error 'WinRM cannot connect' -ErrorAction (Get-MockErrorAction $PesterBoundParameters) }
                'an explicit null' { $null }
                'a version string' { '5.1' }
                'version 4.0' { [version]'4.0' }
                'version 5.0' { [version]'5.0' }
                'two versions' { [version]'5.1'; [version]'4.0' }
            }
        }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $ps = @($result.Checks | Where-Object { $_.Component -eq 'PowerShell' })
        $ps.Count | Should -Be 1
        $ps[0].Status | Should -Be $Status
        $ps[0].Details | Should -BeExactly $Details
        @($result.Checks | Where-Object { $_.Component -eq 'TLS' }).Count | Should -Be 1
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:PsCall
    }
}

# AR-67 (PR-45): ARC_PREREQ_TESTDATA used to replace the OS, PowerShell and disk reads with
# canned values, ARC_PREREQ_FAILFAST rethrew a failed WMI read, and ARC_PREREQ_DEBUG wrote the
# raw WMI objects to %TEMP%. Each row sets one of them; the collectors return sentinels.
Describe 'Test-ArcPrerequisites ignores the removed ARC_PREREQ_* test hooks (AR-67)' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Get-WmiObject -ModuleName $script:ModuleName {
            switch ($Class) {
                'Win32_OperatingSystem' { [pscustomobject]@{ Version = '10.0.20348'; Caption = 'Sentinel Server 2022' } }
                'Win32_LogicalDisk' { [pscustomobject]@{ FreeSpace = 2GB } }
                default { throw "unexpected Get-WmiObject class '$Class'" }
            }
        }
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:PsCall { [version]'7.4.1' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Healthy }
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
        }
    }

    AfterEach {
        # Back to this file's cleared state (BeforeAll); AfterAll restores the caller's values.
        foreach ($name in 'ARC_PREREQ_TESTDATA', 'ARC_PREREQ_FAILFAST', 'ARC_PREREQ_DEBUG') {
            [Environment]::SetEnvironmentVariable($name, $null)
        }
    }

    It 'reads the operating system from WMI with ARC_PREREQ_TESTDATA=1 set' {
        $env:ARC_PREREQ_TESTDATA = '1'

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $os = @($result.Checks | Where-Object { $_.Component -eq 'OperatingSystem' })
        $os.Count | Should -Be 1
        $os[0].Details | Should -BeExactly 'Sentinel Server 2022'
        $os[0].Details | Should -Not -BeLike '*(Mock)*'
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Class -eq 'Win32_OperatingSystem' -and $ComputerName -eq 'TEST-SRV.invalid'
        }
    }

    It 'probes the PowerShell version with ARC_PREREQ_TESTDATA=1 set' {
        $env:ARC_PREREQ_TESTDATA = '1'

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $ps = @($result.Checks | Where-Object { $_.Component -eq 'PowerShell' })
        $ps.Count | Should -Be 1
        $ps[0].Details | Should -BeExactly 'Version 7.4.1'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:PsCall
    }

    It 'reads the free disk space from WMI with ARC_PREREQ_TESTDATA=1 set' {
        $env:ARC_PREREQ_TESTDATA = '1'

        $result = Test-ArcPrerequisites -ServerName $script:Server

        $disk = @($result.Checks | Where-Object { $_.Component -eq 'DiskSpace' })
        $disk.Count | Should -Be 1
        $disk[0].Status | Should -BeFalse
        $disk[0].Details | Should -BeExactly 'Free Space: 2 GB'
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Class -eq 'Win32_LogicalDisk' -and $ComputerName -eq 'TEST-SRV.invalid'
        }
    }

    It 'reports failed WMI reads as failed checks and runs every check with ARC_PREREQ_FAILFAST=1 set' {
        $env:ARC_PREREQ_FAILFAST = '1'
        Mock Get-WmiObject -ModuleName $script:ModuleName { throw 'sentinel WMI failure' }

        $result = Test-ArcPrerequisites -ServerName $script:Server

        @($result.Checks).Count | Should -Be 6
        $result.Success | Should -BeFalse
        $result.Error | Should -BeExactly 'Required prerequisite checks failed: OperatingSystem, DiskSpace'
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Class -eq 'Win32_OperatingSystem' }
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Class -eq 'Win32_LogicalDisk' }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Level -eq 'Error' }
    }

    It 'writes no debug file to %TEMP% with ARC_PREREQ_DEBUG=1 set' {
        $dumpDir = Join-Path $TestDrive 'prereq-debug-temp'
        New-Item -ItemType Directory -Path $dumpDir -Force | Out-Null
        $savedTemp = $env:TEMP
        $env:ARC_PREREQ_DEBUG = '1'
        $env:TEMP = $dumpDir
        try {
            $result = Test-ArcPrerequisites -ServerName $script:Server
        }
        finally {
            $env:TEMP = $savedTemp
        }

        @($result.Checks).Count | Should -Be 6
        Test-Path -LiteralPath (Join-Path $dumpDir 'arc_prereq_checks.json') | Should -BeFalse
        Should -Invoke Get-WmiObject -ModuleName $script:ModuleName -Times 2 -Exactly
    }
}

Describe 'Deploy-ArcAgent with the real prerequisite check' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Get-WmiObject -ModuleName $script:ModuleName {
            switch ($Class) {
                'Win32_OperatingSystem' {
                    [pscustomobject]@{ Version = '10.0.17763'; BuildNumber = '17763'; OSArchitecture = '64-bit'; Caption = 'Microsoft Windows Server 2019' }
                }
                'Win32_LogicalDisk' { [pscustomobject]@{ FreeSpace = 10GB } }
                default { throw "unexpected Get-WmiObject class '$Class'" }
            }
        }
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:PsCall { [version]'5.1' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Reading }
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
        }
    }

    It 'stops at a failed TLS prerequisite and reports it under -ErrorAction SilentlyContinue' {
        $script:Reading = New-TlsReading -SchUseStrongCrypto 0

        $out = @(Deploy-ArcAgent -ServerName $script:Server -WorkspaceId $script:WorkspaceId -ErrorAction SilentlyContinue -Confirm:$false)

        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly 'Required prerequisite checks failed: TLS'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'throws the failed TLS prerequisite by default' {
        $script:Reading = New-TlsReading -SchUseStrongCrypto 0

        { Deploy-ArcAgent -ServerName $script:Server -WorkspaceId $script:WorkspaceId -Confirm:$false } |
            Should -Throw -ExpectedMessage 'Prerequisites not met: Required prerequisite checks failed: TLS'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    # Current behaviour on a healthy host: the gate opens and the next step is still a psm1
    # stub (residual, new at this PR).
    It 'passes the prerequisite gate on a healthy server and stops at the unimplemented backup step' {
        $script:Reading = New-TlsReading

        $out = @(Deploy-ArcAgent -ServerName $script:Server -WorkspaceId $script:WorkspaceId -Confirm:$false)

        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Steps[0].Name | Should -BeExactly 'Prerequisites'
        $out[0].Steps[0].Status | Should -BeExactly 'Success'
        $out[0].Error | Should -BeExactly 'Backup-ArcConfiguration is not implemented.'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }
}

Describe 'Test-TLSConfiguration in module mode' {
    BeforeEach {
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall { $script:Reading }
        $script:Reading = New-TlsReading
    }

    It 'reads the TLS settings on the target server' {
        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Success | Should -BeTrue
        $result.Version | Should -BeExactly 'TLS 1.2'
        $result.Details | Should -BeExactly 'Enabled: not set, OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (DWord), OK'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'reads the Schannel TLS 1.2 client key and the .NET Framework 4 key' {
        InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' } | Out-Null

        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 2 -and
            $ArgumentList[0] -ceq 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\TLS 1.2\Client' -and
            $ArgumentList[1] -ceq 'HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319'
        }
    }

    It 'fails when <Name> is <Shown>' -ForEach @(
        @{ Name = 'SchUseStrongCrypto'; Value = 0; Kind = 'DWord'; Shown = '0 (DWord)' }
        @{ Name = 'SchUseStrongCrypto'; Value = $null; Kind = $null; Shown = 'not set' }
        @{ Name = 'SchUseStrongCrypto'; Value = 2; Kind = 'DWord'; Shown = '2 (DWord)' }
        @{ Name = 'SchUseStrongCrypto'; Value = '1'; Kind = 'String'; Shown = '1 (String)' }
        @{ Name = 'SchUseStrongCrypto'; Value = 1; Kind = 'QWord'; Shown = '1 (QWord)' }
        @{ Name = 'SchUseStrongCrypto'; Value = [uint32]4294967295; Kind = 'DWord'; Shown = '4294967295 (DWord)' }
        @{ Name = 'SystemDefaultTlsVersions'; Value = 0; Kind = 'DWord'; Shown = '0 (DWord)' }
        @{ Name = 'SystemDefaultTlsVersions'; Value = $null; Kind = $null; Shown = 'not set' }
        @{ Name = 'SystemDefaultTlsVersions'; Value = 2; Kind = 'DWord'; Shown = '2 (DWord)' }
        @{ Name = 'SystemDefaultTlsVersions'; Value = '1'; Kind = 'String'; Shown = '1 (String)' }
        @{ Name = 'SystemDefaultTlsVersions'; Value = 1; Kind = 'QWord'; Shown = '1 (QWord)' }
    ) {
        $reading = @{ $Name = $Value; "${Name}Kind" = $Kind }
        $script:Reading = New-TlsReading @reading

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Success | Should -BeFalse
        $result.Version | Should -BeExactly 'TLS 1.2'
        $result.Details | Should -BeLike "*${Name}: $Shown, expected the DWORD 1*"
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'judges the Schannel value <Name> = <Shown>' -ForEach @(
        @{ Name = 'Enabled'; Value = 1; Kind = 'DWord'; Shown = '1 (DWord)'; Pass = $true }
        @{ Name = 'Enabled'; Value = -1; Kind = 'DWord'; Shown = '-1 (DWord)'; Pass = $true }
        @{ Name = 'Enabled'; Value = [uint32]4294967295; Kind = 'DWord'; Shown = '4294967295 (DWord)'; Pass = $true }
        @{ Name = 'Enabled'; Value = 11; Kind = 'DWord'; Shown = '11 (DWord)'; Pass = $true }
        @{ Name = 'Enabled'; Value = 0; Kind = 'DWord'; Shown = '0 (DWord)'; Pass = $false; Reason = 'TLS 1.2 is disabled for clients' }
        @{ Name = 'Enabled'; Value = '1'; Kind = 'String'; Shown = '1 (String)'; Pass = $false; Reason = 'TLS 1.2 is disabled for clients' }
        @{ Name = 'DisabledByDefault'; Value = 0; Kind = 'DWord'; Shown = '0 (DWord)'; Pass = $true }
        @{ Name = 'DisabledByDefault'; Value = 1; Kind = 'DWord'; Shown = '1 (DWord)'; Pass = $false; Reason = 'TLS 1.2 is off unless an application asks for it' }
        @{ Name = 'DisabledByDefault'; Value = [uint32]4294967295; Kind = 'DWord'; Shown = '4294967295 (DWord)'; Pass = $false; Reason = 'TLS 1.2 is off unless an application asks for it' }
        @{ Name = 'DisabledByDefault'; Value = '0'; Kind = 'String'; Shown = '0 (String)'; Pass = $false; Reason = 'TLS 1.2 is off unless an application asks for it' }
    ) {
        $reading = @{ $Name = $Value; "${Name}Kind" = $Kind }
        $script:Reading = New-TlsReading @reading

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Success | Should -Be $Pass
        if ($Pass) {
            $result.Version | Should -BeExactly 'TLS 1.2'
            $result.Details | Should -BeLike "*${Name}: $Shown, OK*"
        }
        else {
            $result.Version | Should -BeNullOrEmpty
            $result.Details | Should -BeLike "*${Name}: $Shown, $Reason*"
        }
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'fails without throwing when the registry read <Case>' -ForEach @(
        @{ Case = 'reports an error'; Details = 'TLS settings could not be read from TEST-SRV.invalid: WinRM cannot connect' }
        @{ Case = 'returns nothing'; Details = 'TLS settings from TEST-SRV.invalid had an unexpected shape.' }
        @{ Case = 'returns an explicit null'; Details = 'TLS settings from TEST-SRV.invalid had an unexpected shape.' }
        @{ Case = 'returns two readings'; Details = 'TLS settings from TEST-SRV.invalid had an unexpected shape.' }
        @{ Case = 'omits a value kind'; Details = 'TLS settings from TEST-SRV.invalid had an unexpected shape.' }
    ) {
        $script:TlsCase = $Case
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            switch ($script:TlsCase) {
                'reports an error' { Write-Error 'WinRM cannot connect' -ErrorAction (Get-MockErrorAction $PesterBoundParameters) }
                'returns nothing' { }
                'returns an explicit null' { $null }
                'returns two readings' { New-TlsReading; New-TlsReading }
                'omits a value kind' { New-TlsReading | Select-Object -Property * -ExcludeProperty SystemDefaultTlsVersionsKind }
            }
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Success | Should -BeFalse
        $result.Version | Should -BeNullOrEmpty
        $result.Details | Should -BeExactly $Details
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }
}

Describe 'Test-TLSConfiguration: its remote registry read' {
    BeforeAll {
        # A throwaway HKCU tree stands in for the two HKLM keys; removed in AfterAll.
        $script:FakeRoot = "HKCU:\Software\AzureArcFramework-TlsTest-$PID"
        $script:FakeSchannel = "$script:FakeRoot\Schannel"
        $script:FakeNet = "$script:FakeRoot\Net"
        New-Item -Path $script:FakeSchannel -Force | Out-Null
        New-Item -Path $script:FakeNet -Force | Out-Null
        New-ItemProperty -Path $script:FakeSchannel -Name 'Enabled' -PropertyType DWord -Value 11 | Out-Null
        New-ItemProperty -Path $script:FakeNet -Name 'SchUseStrongCrypto' -PropertyType DWord -Value 1 | Out-Null
        New-ItemProperty -Path $script:FakeNet -Name 'SystemDefaultTlsVersions' -PropertyType String -Value '1' | Out-Null
    }

    AfterAll {
        if ($script:FakeRoot -and (Test-Path -LiteralPath $script:FakeRoot)) {
            Remove-Item -LiteralPath $script:FakeRoot -Recurse -Force
        }
    }

    BeforeEach {
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
    }

    # The mock runs the real script block, rebuilt from its text so that nothing from the
    # module's scope is available to it (as on the remote endpoint).
    It 'reads each value with its registry kind under its own key' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            & ([scriptblock]::Create("$ScriptBlock")) $script:FakeSchannel $script:FakeNet
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Details | Should -BeExactly 'Enabled: 11 (DWord), OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (String), expected the DWORD 1'
        $result.Success | Should -BeFalse
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'reads a missing Schannel key as values that are not set' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            & ([scriptblock]::Create("$ScriptBlock")) "$script:FakeRoot\NoSuchKey" $script:FakeNet
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Details | Should -BeLike 'Enabled: not set, OK; DisabledByDefault: not set, OK; *'
        $result.Version | Should -BeExactly 'TLS 1.2'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'fails when a key cannot be read for another reason' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            # Both read commands throw, so the row holds whichever one the block uses.
            function Get-Item { throw [System.UnauthorizedAccessException]::new('Requested registry access is not allowed.') }
            function Get-ItemProperty { throw [System.UnauthorizedAccessException]::new('Requested registry access is not allowed.') }
            & ([scriptblock]::Create("$ScriptBlock")) $script:FakeSchannel $script:FakeNet
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Success | Should -BeFalse
        $result.Details | Should -BeExactly 'TLS settings could not be read from TEST-SRV.invalid: Requested registry access is not allowed.'
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }

    It 'reads a value of an unlisted .NET type (a double) as kind Unknown' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            # The same object for both keys: Enabled and SchUseStrongCrypto are doubles.
            function Get-ItemProperty { [pscustomobject]@{ Enabled = [double]1; SchUseStrongCrypto = [double]1; SystemDefaultTlsVersions = 1 } }
            & ([scriptblock]::Create("$ScriptBlock")) $script:FakeSchannel $script:FakeNet
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $result.Details | Should -BeExactly 'Enabled: 1 (Unknown), TLS 1.2 is disabled for clients; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (Unknown), expected the DWORD 1; SystemDefaultTlsVersions: 1 (DWord), OK'
        $result.Success | Should -BeFalse
        $result.Version | Should -BeNullOrEmpty
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }
}

Describe 'Test-TLSConfiguration: its remote registry read over remoting' {
    # Two Windows PowerShell 5.1 sessions: 5.1 is the engine of the default remoting endpoint,
    # since the module passes no -ConfigurationName. One is switched to ConstrainedLanguage
    # in-session, the mode a WDAC or AppLocker policy gives an endpoint. Each row's mock sends
    # the module's own call to a session and points it at a temporary HKCU tree.
    BeforeAll {
        $script:RemoteRoot = "HKCU:\Software\AzureArcFramework-TlsRemote-$PID"
        $remoteRegPath = "Software\AzureArcFramework-TlsRemote-$PID"
        foreach ($sub in 'S1', 'N1', 'S2', 'N2', 'S3', 'N3', 'S4', 'N4', 'Empty', 'Denied') {
            New-Item -Path "$script:RemoteRoot\$sub" -Force | Out-Null
        }
        foreach ($entry in @(
                @{ Sub = 'S1'; Value = 'Enabled'; Type = 'DWord'; Data = [int]-1 }
                @{ Sub = 'N1'; Value = 'SchUseStrongCrypto'; Type = 'DWord'; Data = 1 }
                @{ Sub = 'N1'; Value = 'SystemDefaultTlsVersions'; Type = 'String'; Data = '1' }
                @{ Sub = 'S2'; Value = 'Enabled'; Type = 'QWord'; Data = 1 }
                @{ Sub = 'S2'; Value = 'DisabledByDefault'; Type = 'MultiString'; Data = [string[]]@('0') }
                @{ Sub = 'N2'; Value = 'SchUseStrongCrypto'; Type = 'Binary'; Data = [byte[]]@(1) }
                @{ Sub = 'N2'; Value = 'SystemDefaultTlsVersions'; Type = 'ExpandString'; Data = '1' }
                @{ Sub = 'S3'; Value = 'Enabled'; Type = 'DWord'; Data = 1 }
                @{ Sub = 'S3'; Value = 'DisabledByDefault'; Type = 'DWord'; Data = 0 }
                @{ Sub = 'N3'; Value = 'SchUseStrongCrypto'; Type = 'DWord'; Data = 1 }
                @{ Sub = 'N3'; Value = 'SystemDefaultTlsVersions'; Type = 'DWord'; Data = 1 }
                @{ Sub = 'S4'; Value = 'Enabled'; Type = 'DWord'; Data = [int]::MinValue }
                @{ Sub = 'S4'; Value = 'DisabledByDefault'; Type = 'QWord'; Data = [long]-1 }
                @{ Sub = 'N4'; Value = 'SchUseStrongCrypto'; Type = 'MultiString'; Data = [string[]]@('1', '2') }
                @{ Sub = 'N4'; Value = 'SystemDefaultTlsVersions'; Type = 'Binary'; Data = [byte[]]@(1, 0, 0, 0) }
                @{ Sub = 'Denied'; Value = 'Enabled'; Type = 'DWord'; Data = 1 })) {
            New-ItemProperty -LiteralPath "$script:RemoteRoot\$($entry.Sub)" -Name $entry.Value -PropertyType $entry.Type -Value $entry.Data | Out-Null
        }

        # Values New-ItemProperty has no -PropertyType for; reg.exe writes them:
        # - Res: REG_RESOURCE_LIST and REG_FULL_RESOURCE_DESCRIPTOR, which .NET reads as $null;
        # - NetSibling: compliant values beside a REG_DWORD holding 8 bytes, which the registry
        #   provider fails to read (InvalidCastException);
        # - NetTarget: such a REG_DWORD as SchUseStrongCrypto itself.
        $regFile = Join-Path $TestDrive 'tls-raw-kinds.reg'
        Set-Content -LiteralPath $regFile -Encoding Unicode -Value @(
            'Windows Registry Editor Version 5.00', '',
            "[HKEY_CURRENT_USER\$remoteRegPath\Res]",
            '"Enabled"=hex(8):01,00,00,00',
            '"DisabledByDefault"=hex(9):01,00', '',
            "[HKEY_CURRENT_USER\$remoteRegPath\NetSibling]",
            '"SchUseStrongCrypto"=dword:00000001',
            '"SystemDefaultTlsVersions"=dword:00000001',
            '"Malformed"=hex(4):01,00,00,00,00,00,00,00', '',
            "[HKEY_CURRENT_USER\$remoteRegPath\NetTarget]",
            '"SchUseStrongCrypto"=hex(4):01,00,00,00,00,00,00,00',
            '"SystemDefaultTlsVersions"=dword:00000001')
        & reg.exe import $regFile *> $null
        if ($LASTEXITCODE -ne 0) { throw "reg.exe import failed (exit $LASTEXITCODE)." }

        # The current user may not read the values under 'Denied'. As the key's owner it keeps the
        # right to change its permissions, so AfterAll can remove the rule again.
        $script:DeniedSubKey = "$remoteRegPath\Denied"
        $script:DenyRule = [System.Security.AccessControl.RegistryAccessRule]::new(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().Name,
            [System.Security.AccessControl.RegistryRights]::QueryValues,
            [System.Security.AccessControl.AccessControlType]::Deny)
        function script:Set-TlsDenyRule {
            param([switch]$Add)
            $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:DeniedSubKey,
                [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
                [System.Security.AccessControl.RegistryRights]'ChangePermissions, ReadPermissions')
            try {
                $security = $key.GetAccessControl()
                if ($Add) { $security.AddAccessRule($script:DenyRule) } else { $null = $security.RemoveAccessRule($script:DenyRule) }
                $key.SetAccessControl($security)
            }
            finally { $key.Close() }
        }
        Set-TlsDenyRule -Add

        # New-PSSession -UseWindowsPowerShell needs PowerShell 7. On Windows PowerShell 5.1 this builds the same kind of
        # session, over a runspace in a child powershell.exe; the session type has no public constructor.
        function script:New-Ps51Session {
            if ($PSVersionTable.PSEdition -eq 'Core') { return New-PSSession -UseWindowsPowerShell }
            $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateOutOfProcessRunspace($null)
            $runspace.Open()
            $constructor = [System.Management.Automation.Runspaces.PSSession].GetConstructors('NonPublic, Instance')[0]
            $constructor.Invoke(@($runspace))
        }

        $script:TlsSessions = @{}
        foreach ($sessionMode in 'FullLanguage', 'ConstrainedLanguage') {
            $script:TlsSessions[$sessionMode] = New-Ps51Session
            Microsoft.PowerShell.Core\Invoke-Command -Session $script:TlsSessions[$sessionMode] -ArgumentList $sessionMode -ScriptBlock {
                param($Mode)
                $ExecutionContext.SessionState.LanguageMode = $Mode
            }
        }
    }

    AfterAll {
        try {
            if ($script:TlsSessions) {
                foreach ($session in @($script:TlsSessions.Values)) {
                    if ($session) { Remove-PSSession -Session $session }
                }
            }
        }
        finally {
            if ($script:RemoteRoot -and (Test-Path -LiteralPath $script:RemoteRoot)) {
                try {
                    if ($script:DenyRule -and (Test-Path -LiteralPath "$script:RemoteRoot\Denied")) { Set-TlsDenyRule }
                }
                finally {
                    Remove-Item -LiteralPath $script:RemoteRoot -Recurse -Force
                }
            }
        }
        if ($script:TlsSessions) {
            $ids = @($script:TlsSessions.Values | Where-Object { $_ } | ForEach-Object { $_.InstanceId })
            # Get-PSSession does not list a session of New-Ps51Session on 5.1, so its state is read too.
            $open = @($script:TlsSessions.Values | Where-Object { $_ -and "$($_.State)" -ne 'Closed' })
            if ($open.Count -gt 0 -or @(Get-PSSession | Where-Object { $ids -contains $_.InstanceId }).Count -gt 0) {
                throw 'A Windows PowerShell session of this Describe was not removed.'
            }
        }
    }

    BeforeEach {
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        # The module's own call, sent to the row's session instead of -ComputerName and pointed at
        # the row's keys. It also records the language mode of the session it sent the call to.
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter $script:TlsCall {
            $script:ForwardedMode = Microsoft.PowerShell.Core\Invoke-Command -Session $script:RemoteSession -ScriptBlock {
                "$($ExecutionContext.SessionState.LanguageMode)"
            }
            $forward = @{}
            foreach ($bound in $PesterBoundParameters.Keys) { $forward[$bound] = $PesterBoundParameters[$bound] }
            $forward.Remove('ComputerName')
            $forward['Session'] = $script:RemoteSession
            $forward['ArgumentList'] = $script:RemoteKeys
            Microsoft.PowerShell.Core\Invoke-Command @forward
        }
    }

    It 'reads <Case> over remoting in <LanguageMode>' -ForEach @(
        foreach ($rowMode in 'FullLanguage', 'ConstrainedLanguage') {
            @{ LanguageMode = $rowMode; Case = 'a DWORD with the high bit set, an absent value and a REG_SZ'; Schannel = 'S1'; Net = 'N1'; Success = $false; Version = 'TLS 1.2'
                Details = 'Enabled: 4294967295 (DWord), OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (String), expected the DWORD 1' }
            @{ LanguageMode = $rowMode; Case = 'a QWORD, a MultiString, a Binary and a REG_EXPAND_SZ'; Schannel = 'S2'; Net = 'N2'; Success = $false; Version = $null
                Details = 'Enabled: 1 (QWord), TLS 1.2 is disabled for clients; DisabledByDefault: 0 (MultiString), TLS 1.2 is off unless an application asks for it; SchUseStrongCrypto: 1 (Binary), expected the DWORD 1; SystemDefaultTlsVersions: 1 (String), expected the DWORD 1' }
            @{ LanguageMode = $rowMode; Case = 'a compliant DWORD in every value'; Schannel = 'S3'; Net = 'N3'; Success = $true; Version = 'TLS 1.2'
                Details = 'Enabled: 1 (DWord), OK; DisabledByDefault: 0 (DWord), OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (DWord), OK' }
            @{ LanguageMode = $rowMode; Case = 'a missing Schannel key and a .NET key with no values'; Schannel = 'NoSuchKey'; Net = 'Empty'; Success = $false; Version = 'TLS 1.2'
                Details = 'Enabled: not set, OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: not set, expected the DWORD 1; SystemDefaultTlsVersions: not set, expected the DWORD 1' }
            @{ LanguageMode = $rowMode; Case = 'a DWORD 0x80000000, a QWORD with the high bit set, two strings and DWORD-shaped bytes'; Schannel = 'S4'; Net = 'N4'; Success = $false; Version = $null
                Details = 'Enabled: 2147483648 (DWord), OK; DisabledByDefault: 18446744073709551615 (QWord), TLS 1.2 is off unless an application asks for it; SchUseStrongCrypto: 1 2 (MultiString), expected the DWORD 1; SystemDefaultTlsVersions: 1 0 0 0 (Binary), expected the DWORD 1' }
            @{ LanguageMode = $rowMode; Case = 'a Schannel key whose values the user may not read'; Schannel = 'Denied'; Net = 'N3'; Success = $false; Version = $null
                Details = 'TLS settings could not be read from TEST-SRV.invalid: Requested registry access is not allowed.' }
            @{ LanguageMode = $rowMode; Case = 'no Schannel key and compliant .NET values'; Schannel = 'NoSuchKey'; Net = 'N3'; Success = $true; Version = 'TLS 1.2'
                Details = 'Enabled: not set, OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (DWord), OK' }
            @{ LanguageMode = $rowMode; Case = 'values that .NET reads as null'; Schannel = 'Res'; Net = 'N3'; Success = $false; Version = $null
                Details = 'Enabled:  (Unknown), TLS 1.2 is disabled for clients; DisabledByDefault:  (Unknown), TLS 1.2 is off unless an application asks for it; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (DWord), OK' }
            @{ LanguageMode = $rowMode; Case = 'compliant .NET values beside a malformed REG_DWORD'; Schannel = 'NoSuchKey'; Net = 'NetSibling'; Success = $true; Version = 'TLS 1.2'
                Details = 'Enabled: not set, OK; DisabledByDefault: not set, OK; SchUseStrongCrypto: 1 (DWord), OK; SystemDefaultTlsVersions: 1 (DWord), OK' }
            @{ LanguageMode = $rowMode; Case = 'a malformed REG_DWORD as SchUseStrongCrypto'; Schannel = 'NoSuchKey'; Net = 'NetTarget'; Success = $false; Version = $null
                Details = 'TLS settings could not be read from TEST-SRV.invalid: Specified cast is not valid.' }
        }
    ) {
        $script:RemoteSession = $script:TlsSessions[$LanguageMode]
        $script:RemoteKeys = @("$script:RemoteRoot\$Schannel", "$script:RemoteRoot\$Net")
        $script:ForwardedMode = $null

        # Premise: a Windows PowerShell 5.1 session in which a RegistryKey method call is refused
        # exactly when the row's mode is ConstrainedLanguage.
        $premise = Microsoft.PowerShell.Core\Invoke-Command -Session $script:RemoteSession -ScriptBlock {
            $refused = try { $null = (Get-Item -LiteralPath 'HKCU:\Software').GetValueNames(); $false }
            catch { $_.FullyQualifiedErrorId -like 'MethodInvocationNotSupportedInConstrainedLanguage*' }
            @{ Major = $PSVersionTable.PSVersion.Major; Refused = $refused }
        }
        $premise.Major | Should -Be 5
        $premise.Refused | Should -Be ($LanguageMode -eq 'ConstrainedLanguage')
        if ($Schannel -eq 'Denied') {
            { Get-ItemProperty -LiteralPath "$script:RemoteRoot\Denied" -ErrorAction Stop } | Should -Throw -ExceptionType ([System.Security.SecurityException])
        }
        if ($Net -eq 'Empty') {
            # The key exists and holds no values, so the row reads an empty key, not a missing one.
            Test-Path -LiteralPath "$script:RemoteRoot\Empty" | Should -BeTrue
            @((Get-Item -LiteralPath "$script:RemoteRoot\Empty").Property).Count | Should -Be 0
        }

        $result = InModuleScope $script:ModuleName { Test-TLSConfiguration -ServerName 'TEST-SRV.invalid' }

        $script:ForwardedMode | Should -BeExactly $LanguageMode
        $result.Details | Should -BeExactly $Details
        $result.Success | Should -Be $Success
        $result.Version | Should -Be $Version
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter $script:TlsCall
    }
}

Describe 'Test-LAWorkspace in module mode' {
    BeforeEach {
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
        }
    }

    It 'checks the workspace endpoint on port 443 for <Id>' -ForEach @(
        @{ Id = '11111111-2222-3333-4444-555555555555' }
        @{ Id = 'ABCDEF01-ABCD-ABCD-ABCD-ABCDEF012345' }
    ) {
        $result = InModuleScope $script:ModuleName -Parameters @{ Id = $Id } { param($Id) Test-LAWorkspace -WorkspaceId $Id }

        $result.Success | Should -BeTrue
        $result.Details | Should -BeExactly "Workspace endpoint $Id.ods.opinsights.azure.com reachable on port 443"
        $script:ExpectedHost = "$Id.ods.opinsights.azure.com"
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -ceq $script:ExpectedHost -and $Port -eq 443
        }
    }

    It 'refuses a workspace ID that is not a GUID: <Label>' -ForEach @(
        @{ Label = 'blank'; Id = '   ' }
        @{ Label = 'trailing newline'; Id = "11111111-2222-3333-4444-555555555555`n" }
        @{ Label = 'braces'; Id = '{11111111-2222-3333-4444-555555555555}' }
        @{ Label = 'no hyphens'; Id = '11111111222233334444555555555555' }
        @{ Label = 'leading space'; Id = ' 11111111-2222-3333-4444-555555555555' }
        @{ Label = 'last group 11 digits'; Id = '11111111-2222-3333-4444-55555555555' }
        @{ Label = 'last group 13 digits'; Id = '11111111-2222-3333-4444-5555555555555' }
        @{ Label = 'Kelvin sign'; Id = "11111111-2222-3333-4444-55555555555$([char]0x212A)" }
        @{ Label = 'prefix'; Id = 'x-11111111-2222-3333-4444-555555555555' }
        @{ Label = 'host prefix'; Id = 'evil.example.com/11111111-2222-3333-4444-555555555555' }
        @{ Label = 'host suffix'; Id = '11111111-2222-3333-4444-555555555555.evil' }
        @{ Label = 'ARM resource ID'; Id = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/ws' }
    ) {
        $result = InModuleScope $script:ModuleName -Parameters @{ Id = $Id } { param($Id) Test-LAWorkspace -WorkspaceId $Id }

        $result.Success | Should -BeFalse
        $result.Details | Should -BeExactly 'Workspace ID is not a GUID (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx).'
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'reports an unreachable workspace endpoint' {
        Mock Test-NetConnection -ModuleName $script:ModuleName { [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $false } }

        $result = InModuleScope $script:ModuleName { Test-LAWorkspace -WorkspaceId '11111111-2222-3333-4444-555555555555' }

        $result.Success | Should -BeFalse
        $result.Details | Should -BeExactly 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com not reachable on port 443'
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -ceq '11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com' -and $Port -eq 443
        }
    }

    It 'fails without throwing when the endpoint test <Case>' -ForEach @(
        @{ Case = 'reports an error'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com check failed: name resolution failed' }
        @{ Case = 'throws'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com check failed: name resolution failed' }
        @{ Case = 'returns nothing'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com not reachable on port 443' }
        @{ Case = 'returns an explicit null'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com not reachable on port 443' }
        @{ Case = 'returns no TcpTestSucceeded'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com not reachable on port 443' }
        @{ Case = 'returns two results'; Details = 'Workspace endpoint 11111111-2222-3333-4444-555555555555.ods.opinsights.azure.com not reachable on port 443' }
    ) {
        $script:TncCase = $Case
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            switch ($script:TncCase) {
                'reports an error' { Write-Error 'name resolution failed' -ErrorAction (Get-MockErrorAction $PesterBoundParameters) }
                'throws' { throw 'name resolution failed' }
                'returns nothing' { }
                'returns an explicit null' { $null }
                'returns no TcpTestSucceeded' { [pscustomobject]@{ ComputerName = $ComputerName } }
                'returns two results' {
                    [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true }
                    [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $false }
                }
            }
        }

        $result = InModuleScope $script:ModuleName { Test-LAWorkspace -WorkspaceId '11111111-2222-3333-4444-555555555555' }

        $result.Success | Should -BeFalse
        $result.Details | Should -BeExactly $Details
        Should -Invoke Test-NetConnection -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}
