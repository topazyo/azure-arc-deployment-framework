# Tests for tests/Powershell/_support/Test-WindowsPowerShell51.ps1 (AR-19), which CI's
# Windows PowerShell 5.1 job runs, and for the values of two lines that were rewritten
# from PowerShell 7 syntax and had no exact assertion. The suite itself runs on
# PowerShell 7, so the rows that run the script start powershell.exe, as CI does; one
# row starts pwsh to see the script refuse it.
# Cmdlets are module-qualified: an earlier file in the run (Validation.Tests.ps1)
# replaces New-Item, Test-Path and others with global functions.

BeforeAll {
    $script:CheckScript = (Microsoft.PowerShell.Management\Resolve-Path (Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\_support\Test-WindowsPowerShell51.ps1')).ProviderPath
    $script:WindowsPowerShell = Microsoft.PowerShell.Management\Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    $script:PowerShell7Code = "`$ready = `$true`r`n`$state = `$ready ? 1 : 2"

    function Invoke-Check {
        param([string]$HostExe = $script:WindowsPowerShell, [string]$ModuleRoot)
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:CheckScript)
        if ($ModuleRoot) { $arguments += @('-ModuleRoot', $ModuleRoot) }
        $output = & $HostExe @arguments 2>&1 | Microsoft.PowerShell.Utility\Out-String -Width 400
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }

    # A module with the layout the check reads. Its psm1 loads none of the other files, so a
    # syntax error in one of them reaches the result only through the parse check.
    function New-FixtureModule {
        param([string]$Name, [hashtable]$Replace = @{})
        $files = @{
            'AzureArcFramework.psd1'                 = "@{ RootModule = 'AzureArcFramework.psm1'; ModuleVersion = '1.0.0'; FunctionsToExport = @('Get-First', 'Get-Second') }"
            'AzureArcFramework.psm1'                 = 'function Get-First { 1 }; function Get-Second { 2 }'
            'utils\One.ps1'                          = '$null'
            'core\Two.ps1'                           = '$null'
            'AI\Three.ps1'                           = '$null'
            'monitoring\Install-AMAExtension.ps1'    = '$null'
            'monitoring\Set-DataCollectionRules.ps1' = '$null'
        }
        foreach ($key in $Replace.Keys) { $files[$key] = $Replace[$key] }
        $root = Microsoft.PowerShell.Management\Join-Path $TestDrive $Name
        foreach ($key in $files.Keys) {
            $path = Microsoft.PowerShell.Management\Join-Path $root $key
            $null = Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path (Microsoft.PowerShell.Management\Split-Path $path) -Force
            Microsoft.PowerShell.Management\Set-Content -LiteralPath $path -Value $files[$key] -Encoding ASCII
        }
        return $root
    }
}

Describe 'Test-WindowsPowerShell51.ps1' {
    It 'passes on this repository' {
        $result = Invoke-Check
        $result.Output | Should -Match 'Imported; (\d+) of \1 functions exported\.'
        $result.Output | Should -Not -Match 'FAIL'
        $result.ExitCode | Should -Be 0
    }

    It 'passes on a module that parses, imports and exports what its manifest lists' {
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'good')
        $result.Output | Should -Match 'Parsed 6 files\.\s+Imported; 2 of 2 functions exported\.'
        $result.ExitCode | Should -Be 0
    }

    It 'fails on PowerShell 7 syntax in the psm1 and names the file and line' {
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'ps7-psm1' @{ 'AzureArcFramework.psm1' = $script:PowerShell7Code })
        $result.Output | Should -Match 'FAIL parse: AzureArcFramework\.psm1:2 '
        $result.ExitCode | Should -Be 1
    }

    It 'fails on PowerShell 7 syntax in a loaded file and names each file and line' {
        $loaded = 'utils\One.ps1', 'core\Two.ps1', 'AI\Three.ps1', 'monitoring\Install-AMAExtension.ps1', 'monitoring\Set-DataCollectionRules.ps1'
        $replace = @{}
        foreach ($name in $loaded) { $replace[$name] = $script:PowerShell7Code }
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'ps7-loaded' $replace)
        foreach ($name in $loaded) { $result.Output | Should -Match ([regex]::Escape("FAIL parse: ${name}:2 ")) }
        $result.Output | Should -Match 'Imported; 2 of 2 functions exported\.'
        $result.ExitCode | Should -Be 1
    }

    It 'fails when the manifest lists a function that the module does not define' {
        $manifest = "@{ RootModule = 'AzureArcFramework.psm1'; ModuleVersion = '1.0.0'; FunctionsToExport = @('Get-First', 'Get-Third') }"
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'missing' @{ 'AzureArcFramework.psd1' = $manifest })
        $result.Output | Should -Match 'FAIL exports: 1 of 2 functions; missing: Get-Third'
        $result.ExitCode | Should -Be 1
    }

    It 'fails when the manifest lists no function' {
        $manifest = "@{ RootModule = 'AzureArcFramework.psm1'; ModuleVersion = '1.0.0'; FunctionsToExport = @() }"
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'none' @{ 'AzureArcFramework.psd1' = $manifest })
        $result.Output | Should -Match 'FAIL exports: 0 of 0 functions'
        $result.ExitCode | Should -Be 1
    }

    It 'fails when the import throws' {
        $result = Invoke-Check -ModuleRoot (New-FixtureModule 'throws' @{ 'AzureArcFramework.psm1' = "throw 'load failed'" })
        $result.Output | Should -Match 'FAIL import: load failed'
        $result.ExitCode | Should -Be 1
    }

    It 'refuses to run on PowerShell 7' {
        $result = Invoke-Check -HostExe (Microsoft.PowerShell.Management\Join-Path $PSHOME 'pwsh.exe') -ModuleRoot (New-FixtureModule 'pwsh')
        $result.Output | Should -Match 'FAIL host: this check needs Windows PowerShell 5\.1'
        $result.ExitCode | Should -Be 2
    }
}

Describe 'Status values on lines rewritten for Windows PowerShell 5.1' {
    BeforeAll {
        $src = Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\..\..\src\Powershell'
        . (Microsoft.PowerShell.Management\Join-Path $src 'utils\Test-Prerequisite.ps1')
        . (Microsoft.PowerShell.Management\Join-Path $src 'monitoring\Install-AMAExtension.ps1')
        function Write-Log { param($Message, $Level, $Path) }
        function Test-AMAPrerequisites { param($ServerName) @{ Success = $true } }
        function Set-AzVMExtension { param($Name, $ServerName, $Publisher, $ExtensionType, $Settings) @{ StatusCode = 'OK' } }
        function Test-AMAInstallation { param($ServerName) @{ Success = $script:AmaValid; Details = 'checked' } }
    }

    It 'Test-Prerequisite reports <Expected> when the check after remediation returns <Fixed>' -ForEach @(
        @{ Fixed = $true; Expected = 'Remediated' }
        @{ Fixed = $false; Expected = 'RemediationFailed' }
    ) {
        $script:CheckResults = [System.Collections.Generic.Queue[bool]]::new([bool[]]@($false, $Fixed))
        $requirements = @{ Service = @{
                Required    = $true
                Test        = { @{ Success = $script:CheckResults.Dequeue(); Details = 'state' } }
                Remediation = { @{ Success = $true; Details = 'started' } }
            }
        }
        (Test-Prerequisite -Requirements $requirements -Remediate).Checks[0].Status | Should -BeExactly $Expected
    }

    It 'Install-AMAExtension reports the Validation step as <Expected> when validation returns <Valid>' -ForEach @(
        @{ Valid = $true; Expected = 'Success' }
        @{ Valid = $false; Expected = 'Failed' }
    ) {
        $script:AmaValid = $Valid
        $result = Install-AMAExtension -ServerName 'TEST-SRV' -WorkspaceId 'ws-1'
        ($result.Steps | Where-Object { $_.Name -eq 'Validation' }).Status | Should -BeExactly $Expected
    }
}
