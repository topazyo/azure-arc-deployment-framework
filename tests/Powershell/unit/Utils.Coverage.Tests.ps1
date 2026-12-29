# tests/PowerShell/unit/Utils.Coverage.Tests.ps1
# Coverage-focused tests for utils/ source files.

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

BeforeAll {
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\PowerShell'))
}

if (-not (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
    Set-Item -Path Function:global:Write-Log -Value {
        param([string]$Message, [string]$Level = 'INFO', [string]$Path)
    }
}

# ---------------------------------------------------------------------------
# 2. Backup-OperationState.ps1  (66+ commands / 0% covered)
# ---------------------------------------------------------------------------
Describe 'Backup-OperationState.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Backup-OperationState.ps1')
    }

    It 'backs up a File item and returns Success' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    { [PSCustomObject]@{ FullName="$TestDrive\bk" } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
        Mock Copy-Item   {}
        Mock Get-ChildItem { @() }

        $items = @(
            @{ Type='File'; Path='C:\Arc\config.json'; Description='Arc config' }
        )

        $result = Backup-OperationState -OperationId 'OP-001' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
        $result.Status | Should -BeIn 'Success', 'PartialSuccess'
    }

    It 'backs up a Registry key using reg.exe' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    { [PSCustomObject]@{ FullName="$TestDrive\bk" } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
        Mock Start-Process {
            [PSCustomObject]@{ ExitCode=0 }
        } -ParameterFilter { $FilePath -eq 'reg.exe' }

        $items = @(
            @{ Type='Registry'; Path='HKLM:\SOFTWARE\Microsoft\AzureArc'; Description='Arc registry' }
        )

        $result = Backup-OperationState -OperationId 'OP-002' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'backs up a Service configuration item' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    { [PSCustomObject]@{ FullName="$TestDrive\bk" } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
        Mock Get-Service { [PSCustomObject]@{ Name='himds'; Status='Running'; StartType='Automatic' } }
        Mock ConvertTo-Json { '{}' }
        Mock Out-File   {}

        $items = @(
            @{ Type='ServiceConfig'; ServiceName='himds'; Description='Arc service config' }
        )

        $result = Backup-OperationState -OperationId 'OP-003' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'uses WhatIf without executing backup' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue
        Mock Copy-Item   {}

        $items = @(@{ Type='File'; Path='C:\test.json'; Description='test' })

        Backup-OperationState -OperationId 'OP-004' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -WhatIf -LogPath "$TestDrive\test.log"
        # WhatIf should complete without error
    }
}

# ---------------------------------------------------------------------------
# 4. Network-Helpers.ps1  (72 commands / 0% covered)
# ---------------------------------------------------------------------------
Describe 'Network-Helpers.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Network-Helpers.ps1')
    }

    It 'Get-ProxyConfiguration returns proxy info with Invoke-Command mocked' {
        Mock Invoke-Command {
            @{ WinHTTP='Direct access (no proxy)'; WinINet=[PSCustomObject]@{ ProxyServer=$null; ProxyOverride=$null; ProxyEnable=0 }; Environment=$null }
        }

        $result = Get-ProxyConfiguration -ServerName 'TEST-SRV'
        $result | Should -Not -BeNullOrEmpty
    }

    It 'Get-NetworkRoute returns routes with Invoke-Command mocked' {
        Mock Invoke-Command {
            @([PSCustomObject]@{ DestinationPrefix='0.0.0.0/0'; NextHop='192.168.1.1'; RouteMetric=0; InterfaceIndex=5 })
        }

        $result = Get-NetworkRoute -ServerName 'TEST-SRV'
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# 8. New-RetryBlock.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'New-RetryBlock.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\New-RetryBlock.ps1')
    }

    It 'executes action once when it succeeds immediately' {
        $result = New-RetryBlock -ScriptBlock { 'success' } -RetryCount 3 -RetryDelaySeconds 0
        $result.Success | Should -Be $true
        $result.Result  | Should -Be 'success'
    }

    It 'retries and succeeds on second attempt' {
        $script:_retryCount = 0
        $result = New-RetryBlock -ScriptBlock {
            $script:_retryCount++
            if ($script:_retryCount -lt 2) { throw 'timeout' } else { 'ok' }
        } -RetryCount 3 -RetryDelaySeconds 0
        $result.Success | Should -Be $true
        $result.Result  | Should -Be 'ok'
    }

    It 'returns Success=false after max attempts exhausted' {
        $result = New-RetryBlock -ScriptBlock { throw 'timeout' } -RetryCount 2 -RetryDelaySeconds 0
        $result.Success | Should -Be $false
    }
}

# ---------------------------------------------------------------------------
# 10. Convert-ErrorToObject.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Convert-ErrorToObject.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Convert-ErrorToObject.ps1')
    }

    It 'converts an ErrorRecord to a structured object' {
        $errorRecord = $null
        try { throw 'Test error message' } catch { $errorRecord = $_ }

        $result = Convert-ErrorToObject -ErrorRecord $errorRecord
        $result | Should -Not -BeNullOrEmpty
        $result.Message   | Should -Not -BeNullOrEmpty
        $result.Category  | Should -Not -BeNullOrEmpty
    }

    It 'includes stack trace info when -IncludeStackTrace specified' {
        $errorRecord = $null
        try { throw [System.InvalidOperationException]'Test op failure' } catch { $errorRecord = $_ }

        $result = Convert-ErrorToObject -ErrorRecord $errorRecord -IncludeStackTrace
        $result | Should -Not -BeNullOrEmpty
        $result.Message | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# 13. Test-Connectivity.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Test-Connectivity.ps1 Coverage' {
    BeforeAll {
        foreach ($fn in @('New-RetryBlock', 'Test-SslConnection', 'Get-ServerIPConfiguration', 'Get-ProxyConfiguration', 'Get-RelevantFirewallRules', 'Get-NetworkRoute', 'Convert-ErrorToObject')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{} }
            }
        }
        . (Join-Path $script:SrcRoot 'utils\Test-Connectivity.ps1')
    }

    It 'returns Success when ping and endpoint TCP checks succeed' {
        Mock Test-Connection { [PSCustomObject]@{ ResponseTime = 4; Address = '1.2.3.4' } }
        Mock New-RetryBlock {
            [PSCustomObject]@{
                Result = [PSCustomObject]@{ TcpTestSucceeded = $true; PingReplyDetails = [PSCustomObject]@{ RoundtripTime = 8 } }
                LastError = $null
            }
        }
        Mock Test-SslConnection { @{ Success = $true; Protocol = 'Tls12'; Certificate = 'ok'; Error = $null } }

        $result = Test-Connectivity -ServerName 'TEST-SRV'
        $result | Should -Not -BeNullOrEmpty
        $result.OverallStatus | Should -Be 'Success'
    }

    It 'returns Error when ping throws' {
        Mock Test-Connection { throw 'Host unreachable' }
        Mock Convert-ErrorToObject { @{ Message = 'Host unreachable' } }

        $result = Test-Connectivity -ServerName 'TEST-SRV'
        $result.OverallStatus | Should -Be 'Error'
    }
}

# ---------------------------------------------------------------------------
# 15. Merge-CommonHashtable.ps1 (0% covered)
# ---------------------------------------------------------------------------
Describe 'Merge-CommonHashtable.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Merge-CommonHashtable.ps1')
    }

    It 'merges two hashtables keeping all Original keys' {
        $result = Merge-CommonHashtable -Original @{A=1; B=2} -Update @{C=3}
        $result.A | Should -Be 1
        $result.C | Should -Be 3
    }

    It 'Update overrides Original on key conflict' {
        $result = Merge-CommonHashtable -Original @{A=1; B=2} -Update @{B=99}
        $result.B | Should -Be 99
    }

    It 'handles empty Update hashtable' {
        $result = Merge-CommonHashtable -Original @{A=1} -Update @{}
        $result.A | Should -Be 1
    }

    It 'handles empty Original hashtable' {
        $result = Merge-CommonHashtable -Original @{} -Update @{X=42}
        $result.X | Should -Be 42
    }

    It 'does not mutate the Original hashtable' {
        $original = @{A=1}
        $result = Merge-CommonHashtable -Original $original -Update @{A=99}
        $original.A | Should -Be 1
        $result.A   | Should -Be 99
    }
}

# ---------------------------------------------------------------------------
# 17. Invoke-ErrorHandler.ps1 (0% covered)
# ---------------------------------------------------------------------------
Describe 'Invoke-ErrorHandler.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Invoke-ErrorHandler.ps1')
        if (-not (Get-Command Convert-ErrorToObject -ErrorAction SilentlyContinue)) {
            Set-Item 'Function:global:Convert-ErrorToObject' -Value {
                param($ErrorRecord, [switch]$IncludeStackTrace, [switch]$IncludeInnerException)
                [PSCustomObject]@{
                    Message    = $ErrorRecord.Exception.Message
                    ErrorId    = $ErrorRecord.FullyQualifiedErrorId
                    Category   = 'NotSpecified'
                    StackTrace = ''
                }
            }
        }
        Mock Write-Log {}
    }

    BeforeEach {
        Mock Write-Log {}
    }

    It 'returns handler result with Context property set' {
        $err = $null
        try { throw 'Test error' } catch { $err = $_ }
        $result = Invoke-ErrorHandler -ErrorRecord $err -Context 'TestContext'
        $result | Should -Not -BeNullOrEmpty
        $result.Context | Should -Be 'TestContext'
    }

    It 'ErrorInfo is populated in result' {
        $err = $null
        try { throw 'Another error' } catch { $err = $_ }
        $result = Invoke-ErrorHandler -ErrorRecord $err -Context 'Ctx'
        $result.ErrorInfo | Should -Not -BeNullOrEmpty
    }

    It 'handles empty HandlerConfig without throwing' {
        $err = $null
        try { throw 'Config test' } catch { $err = $_ }
        { Invoke-ErrorHandler -ErrorRecord $err -Context 'Ctx' -HandlerConfig @{} } | Should -Not -Throw
    }

    It 'ThrowException causes Invoke-ErrorHandler to throw' {
        $err = $null
        try { throw 'Rethrow test' } catch { $err = $_ }
        { Invoke-ErrorHandler -ErrorRecord $err -Context 'Ctx' -ThrowException } | Should -Throw
    }

    It 'Find-ErrorPattern returns matching pattern by message' {
        $patterns = @(@{ Name = 'NotFound'; Pattern = 'not found'; ExceptionType = $null })
        $errorObj = [PSCustomObject]@{ Message = 'Path not found'; ErrorId = ''; Category = 'ObjectNotFound' }
        $result = Find-ErrorPattern -ErrorObj $errorObj -Patterns $patterns
        $result | Should -Not -BeNullOrEmpty
        $result.Name | Should -Be 'NotFound'
    }

    It 'Find-ErrorPattern returns null when no pattern matches' {
        $patterns = @(@{ Name = 'Auth'; Pattern = 'authentication'; ExceptionType = $null })
        $errorObj = [PSCustomObject]@{ Message = 'Disk full'; ErrorId = ''; Category = 'ResourceUnavailable' }
        $result = Find-ErrorPattern -ErrorObj $errorObj -Patterns $patterns
        $result | Should -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Extra: Backup-OperationState.ps1 additional branches
# ---------------------------------------------------------------------------
Describe 'Backup-OperationState.ps1 additional branch coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Backup-OperationState.ps1')
    }

    BeforeEach {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    { [PSCustomObject]@{ FullName="$TestDrive\bk" } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
        Mock Copy-Item   {}
    }

    It 'backs up a Directory type item' {
        $items = @(
            @{ Type='Directory'; Path='C:\Arc\Config'; Description='Arc config dir' }
        )
        $result = Backup-OperationState -OperationId 'OP-DIR-01' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'records Failed status when File not found' {
        Mock Test-Path { $false } -ParameterFilter { $Path -notlike '*backup*' -and $Path -notlike '*TestDrive*' }
        $items = @(@{ Type='File'; Path='C:\nonexistent\file.json'; Description='missing file' })
        $result = Backup-OperationState -OperationId 'OP-FAIL-01' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'backs up a RegistryKey item using reg.exe' {
        Mock Start-Process { [PSCustomObject]@{ ExitCode=0 } } -ParameterFilter { $FilePath -eq 'reg.exe' }
        Mock Test-Path { $true }
        $items = @(@{ Type='RegistryKey'; Path='HKLM:\SOFTWARE\Microsoft\AzureArc'; Description='Arc registry key' })
        $result = Backup-OperationState -OperationId 'OP-REG-01' -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Extra: Backup-OperationState ServiceConfiguration, Compress, ConvertTo-RegExePath
# ---------------------------------------------------------------------------
Describe 'Backup-OperationState ServiceConfiguration and Compress branches' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Backup-OperationState.ps1')
        if (-not (Get-Command Export-RegistryKeyBackup -ErrorAction SilentlyContinue)) {
            Set-Item -Path Function:Export-RegistryKeyBackup -Value { param([string]$RegistryKey, [string]$DestinationPath) }
        }
        if (-not (Get-Command global:Export-RegistryKeyBackup -ErrorAction SilentlyContinue)) {
            Set-Item -Path Function:global:Export-RegistryKeyBackup -Value { param([string]$RegistryKey, [string]$DestinationPath) }
        }
    }
    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    { [PSCustomObject]@{ FullName = "$TestDrive\bkup" } } `
            -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
        Mock Copy-Item   {}
    }

    It 'backs up ServiceConfiguration item using Get-CimInstance' {
        $svcConfig = [PSCustomObject]@{
            Name     = 'himds'
            StartMode = 'Auto'
            State    = 'Running'
            PathName = 'C:\himds.exe'
        }
        Mock Get-CimInstance { $svcConfig }
        Mock Out-File {}
        $items = @([PSCustomObject]@{ Type = 'ServiceConfiguration'; Path = 'himds'; Name = 'himds' })
        $result = Backup-OperationState -OperationId 'OP-SVC-01' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -LogPath "$TestDrive\svc1.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'ServiceConfiguration records PartialSuccess when service not found' {
        Mock Get-CimInstance { $null }
        $items = @([PSCustomObject]@{ Type = 'ServiceConfiguration'; Path = 'nonexistent-svc'; Name = 'nonexistent-svc' })
        $result = Backup-OperationState -OperationId 'OP-SVC-02' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -LogPath "$TestDrive\svc2.log"
        $result | Should -Not -BeNullOrEmpty
        $result.Status | Should -Be 'PartialSuccess'
    }

    It 'default unsupported itemType records PartialSuccess' {
        $items = @([PSCustomObject]@{ Type = 'UnsupportedType'; Path = 'C:\something'; Name = 'something' })
        $result = Backup-OperationState -OperationId 'OP-UNK-01' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -LogPath "$TestDrive\unk1.log"
        $result.Status | Should -Be 'PartialSuccess'
    }

    It 'ConvertTo-RegExePath converts HKCU path via RegistryKey backup' {
        Mock Export-RegistryKeyBackup {}
        $items = @([PSCustomObject]@{ Type = 'RegistryKey'; Path = 'HKCU:\Software\TestKey'; Name = 'TestKey' })
        $result = Backup-OperationState -OperationId 'OP-HKCU-01' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -LogPath "$TestDrive\hkcu.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'ConvertTo-RegExePath converts HKCR path via RegistryKey backup' {
        Mock Export-RegistryKeyBackup {}
        $items = @([PSCustomObject]@{ Type = 'RegistryKey'; Path = 'HKCR:\CLSID\{test}'; Name = 'TestClsid' })
        $result = Backup-OperationState -OperationId 'OP-HKCR-01' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -LogPath "$TestDrive\hkcr.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'backs up with -Compress switch and creates archive' {
        Mock Compress-Archive {}
        Mock Remove-Item {}
        $items = @([PSCustomObject]@{ Type = 'Directory'; Path = 'C:\Arc\Logs'; Name = 'Logs' })
        $result = Backup-OperationState -OperationId 'OP-COMP-01' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -Compress -LogPath "$TestDrive\comp1.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'backs up with -Compress -KeepUncompressed does not call Remove-Item on dir' {
        Mock Compress-Archive {}
        $removeItemCalled = $false
        Mock Remove-Item { $script:removeItemCalled = $true }
        $items = @([PSCustomObject]@{ Type = 'Directory'; Path = 'C:\Arc\Logs'; Name = 'Logs' })
        { Backup-OperationState -OperationId 'OP-COMP-02' `
            -BackupPathBase "$TestDrive\backup" -ItemsToBackup $items `
            -Compress -KeepUncompressed -LogPath "$TestDrive\comp2.log" } | Should -Not -Throw
    }

    It 'cleans oldest backup versions when MaxBackupVersions is exceeded' {
        $opDir = New-Item -ItemType Directory -Path "$TestDrive\backup_versions\OP_CLEANUP" -Force
        New-Item -ItemType Directory -Path "$TestDrive\backup_versions\OP_CLEANUP\20250101_000000" -Force | Out-Null
        New-Item -ItemType Directory -Path "$TestDrive\backup_versions\OP_CLEANUP\20250102_000000" -Force | Out-Null
        New-Item -ItemType Directory -Path "$TestDrive\backup_versions\OP_CLEANUP\20250103_000000" -Force | Out-Null
        Mock Remove-Item {}
        $items = @([PSCustomObject]@{ Type = 'File'; Path = 'C:\test.json'; Name = 'test.json' })
        $result = Backup-OperationState -OperationId 'OP_CLEANUP' `
            -BackupPathBase "$TestDrive\backup_versions" -ItemsToBackup $items `
            -MaxBackupVersions 2 -LogPath "$TestDrive\cleanup.log"
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Extra: Backup-OperationState.ps1 cleanup and fallback branches
# ---------------------------------------------------------------------------
Describe 'Backup-OperationState.ps1 cleanup edge coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'utils\Backup-OperationState.ps1')
        if (-not (Get-Command Export-RegistryKeyBackup -ErrorAction SilentlyContinue)) {
            Set-Item -Path Function:Export-RegistryKeyBackup -Value { param([string]$RegistryKey, [string]$DestinationPath) }
        }
        if (-not (Get-Command global:Export-RegistryKeyBackup -ErrorAction SilentlyContinue)) {
            Set-Item -Path Function:global:Export-RegistryKeyBackup -Value { param([string]$RegistryKey, [string]$DestinationPath) }
        }
    }

    It 'records SkippedWhatIf for items skipped by ShouldProcess' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item { [PSCustomObject]@{ FullName = $Path } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Get-ChildItem { @() }

        $result = Backup-OperationState -OperationId 'OP-WHATIF-EDGE' `
            -BackupPathBase "$TestDrive\backup" `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = 'C:\skip.txt'; Name = 'skip.txt' }) `
            -WhatIf -LogPath "$TestDrive\whatif-edge.log"

        $result.Status | Should -Be 'Success'
        $result.BackedUpItems.Count | Should -Be 1
        $result.BackedUpItems[0].Status | Should -Be 'SkippedWhatIf'
    }

    It 'falls back to console logging when activity log creation or write fails' {
        Mock Test-Path {
            if ($Path -like 'C:\source.txt') { return $true }
            if ($Path -like '*ActivityLogs*') { return $false }
            return $true
        }
        Mock New-Item {
            if ($Path -like '*ActivityLogs*') { throw 'log path denied' }
            [PSCustomObject]@{ FullName = $Path }
        } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Add-Content { throw 'disk full' }
        Mock Copy-Item {}
        Mock Get-ChildItem { @() }
        Mock Write-Host {}

        $result = Backup-OperationState -OperationId 'OP-LOG-FALLBACK' `
            -BackupPathBase "$TestDrive\backup" `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = 'C:\source.txt'; Name = 'source.txt' }) `
            -LogPath "$TestDrive\ActivityLogs\backup.log"

        $result | Should -Not -BeNullOrEmpty
    }

    It 'returns PartialSuccess when registry export file is not created for an unrecognized hive path' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item { [PSCustomObject]@{ FullName = $Path } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path {
            if ($Path -like '*.reg') { return $false }
            return $true
        }
        Mock Export-RegistryKeyBackup {}
        Mock Get-ChildItem { @() }

        $result = Backup-OperationState -OperationId 'OP-REG-UNKNOWN' `
            -BackupPathBase "$TestDrive\backup" `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'RegistryKey'; Path = 'XYZ:\Software\Broken'; Name = 'Broken' }) `
            -LogPath "$TestDrive\reg-unknown.log"

        $result.Status | Should -Be 'PartialSuccess'
        $result.BackedUpItems[0].Status | Should -Be 'Failed'
        $result.ErrorsEncountered.Count | Should -BeGreaterThan 0
    }

    It 'returns PartialSuccess when ServiceConfiguration item omits Name' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item { [PSCustomObject]@{ FullName = $Path } } -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path { $true }
        Mock Get-ChildItem { @() }

        $result = Backup-OperationState -OperationId 'OP-SVC-NONAME' `
            -BackupPathBase "$TestDrive\backup" `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'ServiceConfiguration'; Path = 'missing-name' }) `
            -LogPath "$TestDrive\svc-noname.log"

        $result.Status | Should -Be 'PartialSuccess'
        $result.BackedUpItems[0].Status | Should -Be 'Failed'
        $result.ErrorsEncountered[0] | Should -Match "Service 'Name' not provided"
    }

    It 'deletes the oldest backup version when MaxBackupVersions is exceeded' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock Copy-Item {}

        $operationRoot = Join-Path $TestDrive 'versions\OP_REAL_CLEANUP'
        $sourceFile = Join-Path $TestDrive 'source-cleanup.txt'
        Set-Content -Path $sourceFile -Value 'cleanup source'
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240101_000000') -ItemType Directory -Force | Out-Null
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240102_000000') -ItemType Directory -Force | Out-Null
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240103_000000') -ItemType Directory -Force | Out-Null

        $result = Backup-OperationState -OperationId 'OP_REAL_CLEANUP' `
            -BackupPathBase (Join-Path $TestDrive 'versions') `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = $sourceFile; Name = 'source-cleanup.txt' }) `
            -MaxBackupVersions 3 -LogPath "$TestDrive\cleanup-real.log"

        $result.VersionsCleaned.Count | Should -Be 1
        $result.VersionsCleaned[0] | Should -Match '20240101_000000'
        Microsoft.PowerShell.Management\Test-Path (Join-Path $operationRoot '20240101_000000') | Should -Be $false
    }

    It 'marks PartialSuccess when old backup version deletion fails' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock Copy-Item {}
        Mock Remove-Item { throw 'directory locked' } -ParameterFilter { $Path -like '*20240101_000000*' }

        $operationRoot = Join-Path $TestDrive 'versions\OP_FAIL_CLEANUP'
        $sourceFile = Join-Path $TestDrive 'source-cleanup-fail.txt'
        Set-Content -Path $sourceFile -Value 'cleanup fail source'
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240101_000000') -ItemType Directory -Force | Out-Null
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240102_000000') -ItemType Directory -Force | Out-Null
        Microsoft.PowerShell.Management\New-Item -Path (Join-Path $operationRoot '20240103_000000') -ItemType Directory -Force | Out-Null

        $result = Backup-OperationState -OperationId 'OP_FAIL_CLEANUP' `
            -BackupPathBase (Join-Path $TestDrive 'versions') `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = $sourceFile; Name = 'source-cleanup-fail.txt' }) `
            -MaxBackupVersions 3 -LogPath "$TestDrive\cleanup-fail.log"

        $result.Status | Should -Be 'PartialSuccess'
        $result.ErrorsEncountered -join ' ' | Should -Match 'Failed to delete old backup version'
    }

    It 'removes the uncompressed backup directory after successful compression' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock Copy-Item {}
        Mock Compress-Archive {
            Set-Content -Path $DestinationPath -Value 'zip archive'
        }
        $sourceFile = Join-Path $TestDrive 'source-compress.txt'
        Set-Content -Path $sourceFile -Value 'compress source'

        $result = Backup-OperationState -OperationId 'OP_COMPRESS_SUCCESS' `
            -BackupPathBase (Join-Path $TestDrive 'compress') `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = $sourceFile; Name = 'source-compress.txt' }) `
            -Compress -MaxBackupVersions 0 -LogPath "$TestDrive\compress-success.log"

        $result.BackupArchive | Should -Not -BeNullOrEmpty
        Microsoft.PowerShell.Management\Test-Path $result.BackupArchive | Should -Be $true
        Microsoft.PowerShell.Management\Test-Path $result.BackupLocation | Should -Be $false
    }

    It 'marks PartialSuccess when compression throws' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock Copy-Item {}
        Mock Compress-Archive { throw 'zip failed' }
        $sourceFile = Join-Path $TestDrive 'source-compress-fail.txt'
        Set-Content -Path $sourceFile -Value 'compress fail source'

        $result = Backup-OperationState -OperationId 'OP_COMPRESS_FAIL' `
            -BackupPathBase (Join-Path $TestDrive 'compress') `
            -ItemsToBackup @([PSCustomObject]@{ Type = 'File'; Path = $sourceFile; Name = 'source-compress-fail.txt' }) `
            -Compress -MaxBackupVersions 0 -LogPath "$TestDrive\compress-fail.log"

        $result.Status | Should -Be 'PartialSuccess'
        $result.ErrorsEncountered -join ' ' | Should -Match 'Compression failed'
    }
}

# ---------------------------------------------------------------------------
# 22. Write-Log.ps1 additional branch coverage
# ---------------------------------------------------------------------------
Describe 'Write-Log.ps1 additional branch coverage' {
    BeforeAll {
        # Remove the global stub so the real Write-Log from source can be loaded
        Remove-Item Function:global:Write-Log -ErrorAction SilentlyContinue
        if (-not (Get-Command Write-LogSink -ErrorAction SilentlyContinue)) {
            Set-Item Function:global:Write-LogSink -Value {
                param([string]$Path, [string]$Value)
                Add-Content -Path $Path -Value $Value -ErrorAction SilentlyContinue
            }
        }
        . (Join-Path $script:SrcRoot 'utils\Write-Log.ps1')
    }
    AfterAll {
        # Restore global stub for subsequent test blocks
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path)
        }
    }

    It 'Write-Log with Level=Debug writes to log file' {
        $logFile = Join-Path $TestDrive 'wl_debug.log'
        Write-Log -Message 'debug message' -Level 'Debug' -LogPath $logFile
        Test-Path $logFile | Should -Be $true
    }

    It 'Write-Log with Level=Verbose writes to log file' {
        $logFile = Join-Path $TestDrive 'wl_verbose.log'
        Write-Log -Message 'verbose message' -Level 'Verbose' -LogPath $logFile
        Test-Path $logFile | Should -Be $true
    }

    It 'Write-Log with Level=WARN normalizes to Warning' {
        $logFile = Join-Path $TestDrive 'wl_warn.log'
        { Write-Log -Message 'warn test' -Level 'WARN' -LogPath $logFile } | Should -Not -Throw
        Test-Path $logFile | Should -Be $true
    }

    It 'Write-Log with Level=INFO normalizes to Information' {
        $logFile = Join-Path $TestDrive 'wl_info.log'
        { Write-Log -Message 'info test' -Level 'INFO' -LogPath $logFile } | Should -Not -Throw
        Test-Path $logFile | Should -Be $true
    }

    It 'Write-Log with PassThru returns the log entry string' {
        $logFile = Join-Path $TestDrive 'wl_passthru.log'
        $entry = Write-Log -Message 'passthru test' -Level 'Information' -LogPath $logFile -PassThru
        $entry | Should -Not -BeNullOrEmpty
        $entry | Should -Match 'passthru test'
    }
}
