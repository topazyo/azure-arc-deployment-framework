<#
.SYNOPSIS
    Checks that the AzureArcFramework module parses and imports on Windows PowerShell 5.1 (AR-19).
.DESCRIPTION
    CI runs this script with powershell.exe; the other PowerShell jobs use PowerShell 7, which accepts
    syntax that 5.1 does not. It parses the files that AzureArcFramework.psm1 loads, imports the
    manifest, and compares the exported functions with the manifest's FunctionsToExport. It does not
    run any exported command.

    The parse check is separate from the import because the error that the import reports for a file in
    utils, core or AI does not name the file.

    Exit codes: 0 every check passed, 1 a check failed, 2 the host is not Windows PowerShell 5.1.
.PARAMETER ModuleRoot
    Folder that holds AzureArcFramework.psd1. Default: src\Powershell of this repository.
#>
[CmdletBinding()]
param([string]$ModuleRoot)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5) {
    Write-Output "FAIL host: this check needs Windows PowerShell 5.1, not PowerShell $($PSVersionTable.PSVersion)."
    exit 2
}
if (-not $ModuleRoot) { $ModuleRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell' }
$ModuleRoot = (Resolve-Path -LiteralPath $ModuleRoot).ProviderPath
$manifestPath = Join-Path $ModuleRoot 'AzureArcFramework.psd1'

# The psm1 and the files it loads. A loaded file that is missing here still fails the import below.
$files = @('AzureArcFramework.psm1')
foreach ($folder in 'utils', 'core', 'AI') {
    $files += @(Get-ChildItem -LiteralPath (Join-Path $ModuleRoot $folder) -Filter '*.ps1' | ForEach-Object { "$folder\$($_.Name)" })
}
$files += 'monitoring\Install-AMAExtension.ps1', 'monitoring\Set-DataCollectionRules.ps1'

$failures = 0
foreach ($file in $files) {
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ModuleRoot $file), [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        $failures++
        Write-Output "FAIL parse: ${file}:$($parseErrors[0].Extent.StartLineNumber) $($parseErrors[0].Message)"
    }
}
Write-Output "Parsed $($files.Count) files."

try {
    $module = Import-Module -Name $manifestPath -Force -PassThru -WarningAction SilentlyContinue
    # Read through the parser: Import-PowerShellDataFile is not found when a process between pwsh and
    # powershell.exe passes on PowerShell 7's PSModulePath.
    $manifestAst = [System.Management.Automation.Language.Parser]::ParseFile($manifestPath, [ref]$null, [ref]$null)
    $manifest = $manifestAst.Find({ $args[0] -is [System.Management.Automation.Language.HashtableAst] }, $true).SafeGetValue()
    $expected = @($manifest.FunctionsToExport)
    $exported = @($module.ExportedFunctions.Keys)
    $missing = @($expected | Where-Object { $_ -notin $exported })
    if ($expected.Count -eq 0 -or $missing.Count -gt 0) {
        $failures++
        Write-Output "FAIL exports: $($exported.Count) of $($expected.Count) functions; missing: $($missing -join ', ')"
    }
    else {
        Write-Output "Imported; $($exported.Count) of $($expected.Count) functions exported."
    }
}
catch {
    $failures++
    Write-Output "FAIL import: $($_.Exception.Message)"
}

if ($failures -gt 0) { exit 1 }
Write-Output "Windows PowerShell $($PSVersionTable.PSVersion): all checks passed."
exit 0
