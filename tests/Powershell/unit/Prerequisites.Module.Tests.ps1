# Test-ArcPrerequisites in module mode, with only its external collectors mocked (AR-32, PR-25).
# Get-WmiObject, Invoke-Command, Test-NetConnection and Write-Log are mocked. The module's
# own helpers (Test-TLSConfiguration, Test-LAWorkspace, Test-OSCompatibility) are never
# mocked here, so the result shows what the exported command really does.
#
# Tests tagged KnownDefect pin a defect and must fail until it is fixed (the CI KnownDefect
# step enforces this). Each asserts only its own defect's message, so a wrong result that
# no longer carries that message makes it pass and turns CI red. A setup error inside a
# tagged row also counts as a failure, so the untagged rows pin the shared harness, and
# the KnownDefect run's failure messages show which defect each tagged row hit.
#
# The psm1 defines its Test-TLSConfiguration/Test-LAWorkspace stubs only when Get-Command
# finds no command of that name at import, and earlier test files leave global functions of
# those names (some return Success=$true). BeforeAll therefore saves those globals by value,
# removes them before importing the module, and AfterAll restores them.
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

    # A function that belongs to no module is a test-file leftover (Set-Item Function:global:).
    $script:SavedGlobals = @{}
    $globalState = (Get-Variable -Name ExecutionContext -Scope Global -ValueOnly).SessionState
    foreach ($name in 'Test-TLSConfiguration', 'Test-LAWorkspace', 'Test-OSCompatibility', 'Test-NetConnection', 'Invoke-Command', 'Get-WmiObject') {
        $leftover = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { $null -eq $_.Module }
        if ($leftover) {
            $script:SavedGlobals[$name] = $leftover.ScriptBlock
            $globalState.InvokeProvider.Item.Remove("Function:\$name", $false)
        }
    }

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
}

AfterAll {
    # Restore first, so a failure below cannot leak the cleared state into later files.
    foreach ($name in $script:SavedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $script:SavedEnv[$name])
    }
    foreach ($name in $script:SavedGlobals.Keys) {
        Set-Item -Path "Function:global:$name" -Value $script:SavedGlobals[$name]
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
        # Any remote call other than the PowerShell version probe must be mocked by its row.
        Mock Invoke-Command -ModuleName $script:ModuleName { throw 'unexpected Invoke-Command: mock it' }
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter { "$ScriptBlock" -match 'PSVersionTable' } { [version]'5.1' }
        Mock Test-NetConnection -ModuleName $script:ModuleName {
            [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
        }
    }

    It 'resolves the prerequisite helpers from the module source, not from test globals' {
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
        foreach ($command in $commands) {
            "$($command.Name) in [$($command.Module)]" | Should -Be "$($command.Name) in [$script:ModuleName]"
            "$($command.Name) from $($command.File)" | Should -BeLike "$($command.Name) from $($script:SrcRoot)\*"
        }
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
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -eq 'TEST-SRV.invalid' -and "$ScriptBlock" -match 'PSVersionTable'
        }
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

    # AR-06, fixed by PR-33: the TLS step calls the psm1 throw-stub, so the exported command
    # can never pass its prerequisite gate.
    It 'does not call the unimplemented Test-TLSConfiguration stub' -Tag 'KnownDefect' {
        $result = Test-ArcPrerequisites -ServerName $script:Server
        "$($result.Error)" | Should -Not -Match 'Test-TLSConfiguration is not implemented'
    }

    # AR-06, fixed by PR-33: with -WorkspaceId (the call Deploy-ArcAgent makes) the workspace
    # step also reaches a psm1 throw-stub, so a TLS-only fix still leaves this row failing.
    # Absence of the message is not proof the workspace check ran: the fix PR adds positive
    # rows (every check present and passing, with and without -WorkspaceId).
    It 'checks a workspace without the unimplemented prerequisite stubs' -Tag 'KnownDefect' {
        $result = Test-ArcPrerequisites -ServerName $script:Server -WorkspaceId $script:WorkspaceId
        "$($result.Error)" | Should -Not -Match 'Test-(TLSConfiguration|LAWorkspace) is not implemented'
    }

    # AR-06, fixed by PR-33: an unreachable host returns no version, and reading .Major off
    # $null under the module's StrictMode aborts every later check.
    It 'reports an unreachable PowerShell probe without a property error' -Tag 'KnownDefect' {
        Mock Invoke-Command -ModuleName $script:ModuleName -ParameterFilter { "$ScriptBlock" -match 'PSVersionTable' } { }

        $result = Test-ArcPrerequisites -ServerName $script:Server
        "$($result.Error)" | Should -Not -Match "property 'Major' cannot be found"
    }
}
