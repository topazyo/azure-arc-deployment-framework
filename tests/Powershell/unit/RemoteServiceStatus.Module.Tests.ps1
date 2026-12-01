# Service reads go to the target computer, never to the local machine (AR-59, PR-39).
# Get-Service has no -ComputerName on PowerShell 7, so the module reads services through
# Get-RemoteServiceStatus (Get-CimInstance Win32_Service). The mocks sit at the CIM seam, in the
# module's scope; in the consumer rows a Get-CimInstance call without -ComputerName stands for the
# local machine and throws, so a read that falls back to it fails the row. Server names are under
# .invalid: nothing here touches the network or the host's services.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Remote = 'SRV-01.invalid'

    function script:New-CimService {
        param([string]$Name, [string]$State = 'Running', [string]$StartMode = 'Auto')
        [PSCustomObject]@{ Name = $Name; State = $State; StartMode = $StartMode; DisplayName = "$Name display" }
    }
}

Describe 'Get-RemoteServiceStatus in module mode (AR-59)' {
    BeforeEach {
        Mock Get-CimInstance -ModuleName $script:ModuleName { New-CimService -Name 'himds' }
    }

    It 'queries a remote server with -ComputerName and the service name filter' {
        $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
            param($Server)
            Get-RemoteServiceStatus -ServerName $Server -Name 'himds'
        }
        $result.Status | Should -BeExactly 'Running'
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -eq $script:Remote -and $ClassName -eq 'Win32_Service' -and $Filter -eq "Name='himds'"
        }
    }

    It 'queries this computer without -ComputerName for <Label>' -ForEach @(
        @{ Label = 'localhost'; Server = 'localhost' }
        @{ Label = '.'; Server = '.' }
        @{ Label = 'its own name'; Server = $env:COMPUTERNAME }
    ) {
        InModuleScope $script:ModuleName -Parameters @{ Server = $Server } {
            param($Server)
            Get-RemoteServiceStatus -ServerName $Server -Name 'himds'
        } | Out-Null
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { -not $ComputerName }
    }

    It 'returns Get-Service names for the state and start mode' {
        Mock Get-CimInstance -ModuleName $script:ModuleName { New-CimService -Name 'himds' -State 'Start Pending' -StartMode 'Auto' }
        $result = InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' }
        $result.Name | Should -BeExactly 'himds'
        $result.DisplayName | Should -BeExactly 'himds display'
        $result.Status | Should -BeExactly 'StartPending'
        $result.StartType | Should -BeExactly 'Automatic'
    }

    It 'keeps a start mode that has the same name in Get-Service' {
        Mock Get-CimInstance -ModuleName $script:ModuleName { New-CimService -Name 'himds' -State 'Stopped' -StartMode 'Manual' }
        $result = InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' }
        $result.Status | Should -BeExactly 'Stopped'
        $result.StartType | Should -BeExactly 'Manual'
    }

    It 'returns $null for a service that does not exist' {
        Mock Get-CimInstance -ModuleName $script:ModuleName { }
        $result = InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' }
        $result | Should -BeNullOrEmpty
    }

    It 'throws when the query fails' {
        Mock Get-CimInstance -ModuleName $script:ModuleName { throw 'WinRM failed' }
        { InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' } } |
            Should -Throw '*WinRM failed*'
    }

    It 'throws when the query reports a non-terminating error' {
        # Like the cmdlet, the mock's error honours the -ErrorAction the caller passed.
        Mock Get-CimInstance -ModuleName $script:ModuleName { Write-Error 'Access is denied.' -ErrorAction $PesterBoundParameters['ErrorAction'] }
        { InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' } } |
            Should -Throw '*Access is denied.*'
    }

    It 'rejects a service name that could change the WQL filter' {
        $err = { InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name "x' OR Name='y" } } |
            Should -Throw -PassThru
        # Through InModuleScope the id ends in ',InModuleScope'; the validation part is what counts.
        $err.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationError,*'
        $err.Exception.Message | Should -BeLike "*parameter 'Name'*"
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'rejects a service name with a trailing newline' {
        { InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name "himds`n" } } |
            Should -Throw -ExpectedMessage "*parameter 'Name'*"
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'reads an instance without a start mode or display name' {
        Mock Get-CimInstance -ModuleName $script:ModuleName { [PSCustomObject]@{ Name = 'himds'; State = 'Running' } }
        $result = InModuleScope $script:ModuleName { Get-RemoteServiceStatus -ServerName 'localhost' -Name 'himds' }
        $result.Status | Should -BeExactly 'Running'
        $result.StartType | Should -BeExactly ''
        $result.DisplayName | Should -BeNullOrEmpty
    }
}

Describe 'Service reads of the module''s consumers go to the target (AR-59)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        # The local machine: any service read without -ComputerName.
        Mock Get-CimInstance -ModuleName $m { throw 'local service read' }
    }

    Context 'Test-DeploymentHealth -ValidateAMA' {
        BeforeEach {
            Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Connected' } }
            Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true } }
        }

        It 'reads the AMA service on the target' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='AzureMonitorAgent'" } {
                New-CimService -Name 'AzureMonitorAgent'
            }
            $result = Test-DeploymentHealth -ServerName $script:Remote -ValidateAMA
            $component = $result.Components | Where-Object { $_.Name -eq 'AMAService' }
            $component.Status | Should -BeTrue
            $component.Details | Should -BeExactly 'Service Status: Running'
        }

        It 'reports an AMA service the target does not have as NotInstalled' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote } { }
            $result = Test-DeploymentHealth -ServerName $script:Remote -ValidateAMA
            $component = $result.Components | Where-Object { $_.Name -eq 'AMAService' }
            $component.Status | Should -BeFalse
            $component.Details | Should -BeExactly 'Service Status: NotInstalled'
        }
    }

    Context 'Get-ArcAgentConfig' {
        BeforeEach {
            $agentRoot = "\\$($script:Remote)\c$\Program Files\Azure Connected Machine Agent"
            $script:AgentConfigPath = "$agentRoot\config\agentconfig.json"
            $script:AgentPaths = @($agentRoot, $script:AgentConfigPath)
            Mock Test-Connection -ModuleName $script:ModuleName { $true }
            Mock Test-Path -ModuleName $script:ModuleName -ParameterFilter { "$Path" -like "\\$($script:Remote)\*" } {
                "$Path" -in $script:AgentPaths
            }
            Mock Get-Content -ModuleName $script:ModuleName -ParameterFilter { "$Path" -eq $script:AgentConfigPath } {
                '{"resourceId":"/subscriptions/s/resourceGroups/r/providers/Microsoft.HybridCompute/machines/m","tenantId":"t","location":"l","machineName":"m","tags":{}}'
            }
        }

        It 'reads both agent services on the target' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='himds'" } {
                New-CimService -Name 'himds' -State 'Running'
            }
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='gcad'" } {
                New-CimService -Name 'gcad' -State 'Stopped' -StartMode 'Manual'
            }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Get-ArcAgentConfig -ServerName $Server
            }
            $result.ServiceConfig.HIMDSService.Status | Should -BeExactly 'Running'
            $result.ServiceConfig.GCADService.Status | Should -BeExactly 'Stopped'
            $result.ServiceConfig.GCADService.StartType | Should -BeExactly 'Manual'
        }

        It 'records a failed service query as an error and still reads the config files' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='himds'" } {
                throw 'WinRM failed'
            }
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='gcad'" } { }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Get-ArcAgentConfig -ServerName $Server
            }
            $result.ServiceConfig.HIMDSService.Error | Should -BeExactly 'Service query failed: WinRM failed'
            $result.ServiceConfig.GCADService | Should -BeNullOrEmpty
            $result.ConfigFound | Should -BeTrue
            $result.Error | Should -BeNullOrEmpty
        }
    }

    Context 'Get-AMAConfig' {
        BeforeEach {
            Mock Invoke-Command -ModuleName $script:ModuleName { $null }
        }

        It 'reads the AMA service on the target' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote -and $Filter -eq "Name='AzureMonitorAgent'" } {
                New-CimService -Name 'AzureMonitorAgent' -State 'Running'
            }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Get-AMAConfig -ServerName $Server
            }
            # One result: the early exits used to return it AND let the end block emit it again.
            @($result).Count | Should -Be 1
            $result.ServiceStatus | Should -BeExactly 'Running'
            $result.ServiceStartType | Should -BeExactly 'Automatic'
            $result.Error | Should -BeExactly 'Configuration files not found'
        }

        It 'reports an AMA service the target does not have as not installed, in one result' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote } { }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Get-AMAConfig -ServerName $Server
            }
            @($result).Count | Should -Be 1
            $result.Error | Should -BeExactly 'AMA service not installed'
        }

        It 'reports a failed service query as an error, not as a service that is not installed' {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { $ComputerName -eq $script:Remote } { throw 'WinRM failed' }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Get-AMAConfig -ServerName $Server
            }
            $result.Error | Should -BeExactly 'WinRM failed'
        }
    }

    # PR-41 (AR-09) replaced PR-39's refusal of a remote target: the restart runs on the target
    # through Invoke-Command, and its state is read back from the target. -Confirm:$false: the
    # restart asks for confirmation (ConfirmImpact High), and nothing here may prompt.
    Context 'Repair-AMAService' {
        BeforeAll {
            $script:SavedConfirmPreference = $global:ConfirmPreference
            $global:ConfirmPreference = 'None'
        }
        AfterAll {
            $global:ConfirmPreference = $script:SavedConfirmPreference
        }

        BeforeEach {
            $m = $script:ModuleName
            Mock Invoke-Command -ModuleName $m { }
            Mock Stop-Service -ModuleName $m { throw 'unexpected local Stop-Service' }
            Mock Start-Service -ModuleName $m { throw 'unexpected local Start-Service' }
            Mock Restart-Service -ModuleName $m { throw 'unexpected local Restart-Service' }
            Mock Get-Service -ModuleName $m { throw 'unexpected local Get-Service' }
            Mock Get-CimInstance -ModuleName $m { throw 'unexpected local CIM read' }
            Mock Get-CimInstance -ModuleName $m -ParameterFilter { $ComputerName -eq $script:Remote } { New-CimService -Name 'AzureMonitorAgent' }
        }

        It 'restarts a remote target''s service on that target, never on this computer' {
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Remote } {
                param($Server)
                Repair-AMAService -ServerName $Server -Confirm:$false
            }
            $result.Success | Should -BeTrue
            Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                "$ComputerName" -eq $script:Remote -and $ArgumentList[0] -eq 'AzureMonitorAgent'
            }
            Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ComputerName -eq $script:Remote }
            Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { -not $ComputerName }
            Should -Invoke Stop-Service -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Start-Service -ModuleName $script:ModuleName -Times 0 -Exactly
            Should -Invoke Restart-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        }

        It 'restarts the service without -ComputerName when the target is this computer as <Label>' -ForEach @(
            @{ Label = 'localhost'; Server = 'localhost' }
            @{ Label = '.'; Server = '.' }
            @{ Label = 'its own name'; Server = $env:COMPUTERNAME }
        ) {
            Mock Get-CimInstance -ModuleName $script:ModuleName -ParameterFilter { -not $ComputerName } { New-CimService -Name 'AzureMonitorAgent' }
            $result = InModuleScope $script:ModuleName -Parameters @{ Server = $Server } {
                param($Server)
                Repair-AMAService -ServerName $Server -Confirm:$false
            }
            $result.Success | Should -BeTrue
            Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                -not $ComputerName -and $ArgumentList[0] -eq 'AzureMonitorAgent'
            }
        }
    }
}
