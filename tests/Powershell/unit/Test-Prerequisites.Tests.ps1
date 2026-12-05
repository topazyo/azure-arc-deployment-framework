BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\core\Test-ArcPrerequisites.ps1')
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Test-Connectivity.ps1')
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Write-Log.ps1')

    $testServer = "TestServer"
    $testWorkspaceId = "TestWorkspaceId"

    # Ensure commands exist for mocking
    $cmds = @('Test-OSCompatibility','Test-TLSConfiguration','Test-LAWorkspace','Test-NetConnection','Write-Log')
    foreach ($cmd in $cmds) {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
            Set-Item -Path "Function:global:$cmd" -Value ([scriptblock]::Create("throw 'Command $cmd must be mocked in unit tests.'"))
        }
    }

    # Baseline mocks to avoid external calls; contexts override as needed
    Mock Test-OSCompatibility { $true }
    # The TLS and workspace mocks stand in for the helpers, which read the target server; the
    # real helpers are tested in module mode in Prerequisites.Module.Tests.ps1.
    Mock Test-TLSConfiguration { @{ Success = $true; Version = 'TLS 1.2'; Details = 'Mock TLS OK' } }
    Mock Test-LAWorkspace { @{ Success = $true; Details = 'Workspace OK' } }
    Mock Test-NetConnection {
        [pscustomobject]@{ ComputerName = $ComputerName; TcpTestSucceeded = $true; PingSucceeded = $true }
    }
    Mock Invoke-Command { [version]'5.1' }
    # The OS and disk reads on the target server; rows override these as needed. The mocks wrap
    # this file's own throwing stub, not the host's command (pwsh 7 may have none) or a stub an
    # earlier file left. A module-less global of that name is saved and restored in AfterAll.
    $script:SavedWmiGlobal = Get-Command -Name Get-WmiObject -CommandType Function -ErrorAction SilentlyContinue |
        Where-Object { $null -eq $_.Module } | Select-Object -First 1 -ExpandProperty ScriptBlock
    Set-Item -Path Function:global:Get-WmiObject -Value {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string]$Class, [string]$ComputerName, [string]$Filter)
        throw 'Get-WmiObject test stub: mock it.'
    }
    Mock Get-WmiObject {
        switch ($Class) {
            'Win32_OperatingSystem' { [PSCustomObject]@{ Version = '10.0.17763'; Caption = 'Microsoft Windows Server 2019'; BuildNumber = '17763' } }
            'Win32_LogicalDisk' { [PSCustomObject]@{ FreeSpace = 10GB } }
            default { throw "unexpected Get-WmiObject class '$Class'" }
        }
    }
}

AfterAll {
    if ($script:SavedWmiGlobal) {
        Set-Item -Path Function:global:Get-WmiObject -Value $script:SavedWmiGlobal
    }
    else {
        $globalState = (Get-Variable -Name ExecutionContext -Scope Global -ValueOnly).SessionState
        $globalState.InvokeProvider.Item.Remove('Function:\Get-WmiObject', $false)
    }
}

Describe 'Test-ArcPrerequisites' {
    Context 'System Requirements Validation' {
        It 'Should validate OS version compatibility' {
            Mock Get-WmiObject {
                return [PSCustomObject]@{
                    Version = '10.0.17763'
                    Caption = 'Microsoft Windows Server 2019'
                    BuildNumber = '17763'
                }
            }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Checks | Where-Object { $_.Component -eq 'OperatingSystem' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }

        It 'Should validate PowerShell version' {
            Mock Invoke-Command {
                return [version]'5.1'
            } -ParameterFilter { $ScriptBlock.ToString() -match 'PSVersionTable' }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Checks | Where-Object { $_.Component -eq 'PowerShell' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }

        It 'Should validate disk space requirements' {
            Mock Get-WmiObject {
                return [PSCustomObject]@{
                    FreeSpace = 10GB
                }
            } -ParameterFilter { $Class -eq 'Win32_LogicalDisk' }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Checks | Where-Object { $_.Component -eq 'DiskSpace' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }
    }

    Context 'Network Connectivity Validation' {
        BeforeEach {
            Mock Test-NetConnection { 
                return [PSCustomObject]@{
                    ComputerName = $ComputerName
                    TcpTestSucceeded = $true
                    PingSucceeded = $true
                }
            }
        }

        It 'Should validate Arc endpoint connectivity' {
            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Checks | Where-Object { $_.Component -eq 'Network-Arc' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }

        It 'Should validate AMA endpoint connectivity when workspace provided' {
            $result = Test-ArcPrerequisites -ServerName $testServer -WorkspaceId $testWorkspaceId
            $result.Checks | Where-Object { $_.Component -eq 'Network-AMA' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }

        It 'Should handle network connectivity failures' {
            Mock Test-NetConnection { 
                return [PSCustomObject]@{
                    ComputerName = $ComputerName
                    TcpTestSucceeded = $false
                    PingSucceeded = $false
                }
            }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Success | Should -Be $false
        }
    }

    Context 'Workspace Validation' {
        It 'Should validate Log Analytics workspace when provided' {
            Mock Test-LAWorkspace {
                return @{
                    Success = $true
                    Details = "Workspace validation successful"
                }
            }

            $result = Test-ArcPrerequisites -ServerName $testServer -WorkspaceId $testWorkspaceId
            $result.Checks | Where-Object { $_.Component -eq 'LogAnalytics' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }

        It 'Should handle workspace validation failures' {
            Mock Test-LAWorkspace {
                return @{
                    Success = $false
                    Details = "Invalid workspace ID"
                }
            }

            $result = Test-ArcPrerequisites -ServerName $testServer -WorkspaceId $testWorkspaceId
            $result.Checks | Where-Object { $_.Component -eq 'LogAnalytics' } | 
                Select-Object -ExpandProperty Status | Should -Be $false
        }
    }

    Context 'TLS Configuration' {
        It 'Should validate TLS 1.2 configuration' {
            Mock Test-TLSConfiguration {
                return @{
                    Success = $true
                    Version = "TLS 1.2"
                    Details = "Mock TLS OK"
                }
            }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Checks | Where-Object { $_.Component -eq 'TLS' } | 
                Select-Object -ExpandProperty Status | Should -Be $true
        }
    }

    Context 'Error Handling' {
        # A failed WMI read fails the OS and disk checks; the other checks still run.
        It 'Should handle WMI query failures gracefully' {
            Mock Get-WmiObject { throw "WMI error" }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Success | Should -Be $false
            $result.Error | Should -BeExactly 'Required prerequisite checks failed: OperatingSystem, DiskSpace'
            Should -Invoke Get-WmiObject -Times 2 -Exactly
        }

        # A check that throws ends the run; the outer catch logs it as an error.
        It 'Should log errors appropriately' {
            Mock Write-Log { }
            Mock Test-TLSConfiguration { throw "Test error" }

            $result = Test-ArcPrerequisites -ServerName $testServer
            $result.Error | Should -BeExactly 'Test error'
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'Error' -and $Message -match 'Test error'
            }
        }
    }
}