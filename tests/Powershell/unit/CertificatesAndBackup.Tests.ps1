# tests/Powershell/unit/CertificatesAndBackup.Tests.ps1
using namespace System.Management.Automation

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

Describe 'Backup-OperationState.ps1' {
    BeforeAll {
        $base = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
        $script:BackupScriptPath = [System.IO.Path]::GetFullPath((Join-Path $base '..\..\..\src\Powershell\utils\Backup-OperationState.ps1'))
        . $script:BackupScriptPath
    }

    It 'produces an archive when Compress is used' {
        $filePath = Join-Path $TestDrive 'data.txt'
        'sample' | Set-Content -Path $filePath -Encoding ASCII
        $items = @(@{ Type = 'File'; Path = $filePath })

        $summary = Backup-OperationState -OperationId 'TEST_OP' -BackupPathBase $TestDrive -ItemsToBackup $items -Compress

        $summary.BackupArchive | Should -Not -BeNullOrEmpty
        Test-Path $summary.BackupArchive | Should -BeTrue
        Test-Path $summary.BackupLocation | Should -BeFalse
    }

    It 'retains directory when KeepUncompressed is set' {
        $filePath = Join-Path $TestDrive 'data2.txt'
        'sample2' | Set-Content -Path $filePath -Encoding ASCII
        $items = @(@{ Type = 'File'; Path = $filePath })

        $summary = Backup-OperationState -OperationId 'TEST_OP2' -BackupPathBase $TestDrive -ItemsToBackup $items -Compress -KeepUncompressed

        Test-Path $summary.BackupArchive | Should -BeTrue
        Test-Path $summary.BackupLocation | Should -BeTrue
    }
}
