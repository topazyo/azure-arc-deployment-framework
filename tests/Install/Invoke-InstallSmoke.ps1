# Installer smoke test (AR-23, PR-47), run by the install-smoke job in .github/workflows/ci.yml.
#
# It runs install.ps1 for real: Install-Module, pip install, and a write to the Machine
# PSModulePath. It therefore runs only on a disposable GitHub Actions runner and refuses anywhere
# else. Two phases:
#   1. install.ps1 from this checkout into <WorkRoot>\good\AzureArcFramework must exit 0. A
#      separate child import must then load the module with ConfigPath and PythonRoot inside the
#      install folder, the Machine PSModulePath must contain the install folder's parent, and the
#      installed engine must load (--help exits 0).
#   2. install.ps1 from a staged copy of this checkout whose engine exits 3 must fail the
#      installer's own self-test: exit 1 and "Python self-test failed" in its output.
# Exit 0 when both phases pass, 1 otherwise, with every failed check listed.

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$WorkRoot
)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') {
    throw 'Invoke-InstallSmoke.ps1 installs modules and writes the Machine PSModulePath; it runs only on a GitHub Actions runner.'
}

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$hostExe = Join-Path $PSHOME 'pwsh.exe'
$failures = [System.Collections.Generic.List[string]]::new()

function Format-Literal([string]$Value) {
    "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value) + "'"
}

function Invoke-Installer([string]$Script, [string]$InstallPath, [string]$LogName) {
    $log = Join-Path $WorkRoot $LogName
    & $hostExe -NoProfile -NonInteractive -File $Script -InstallPath $InstallPath *> $log
    $exitCode = $LASTEXITCODE
    Write-Host "---- $LogName (exit $exitCode) ----"
    Get-Content -LiteralPath $log | Write-Host
    [pscustomobject]@{ ExitCode = $exitCode; Text = (Get-Content -LiteralPath $log -Raw) }
}

New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null

# Phase 1: the repository installs, and the installed module imports with its own config and engine.
$installed = Join-Path $WorkRoot 'good\AzureArcFramework'
$good = Invoke-Installer -Script (Join-Path $repoRoot 'install.ps1') -InstallPath $installed -LogName 'install-good.log'
if ($good.ExitCode -ne 0) { $failures.Add("install.ps1 exited $($good.ExitCode) on this checkout.") }

$layoutCommand = @"
Import-Module -Name $(Format-Literal (Join-Path $installed 'AzureArcFramework.psd1')) -ErrorAction Stop
`$module = Get-Module -Name AzureArcFramework
& `$module { 'LAYOUT ' + ([pscustomobject]@{ ConfigPath = [System.IO.Path]::GetFullPath(`$script:ConfigPath); PythonRoot = [System.IO.Path]::GetFullPath(`$script:PythonRoot) } | ConvertTo-Json -Compress) }
"@
$encodedLayoutCommand = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($layoutCommand))
$layoutOutput = @(& $hostExe -NoProfile -NonInteractive -EncodedCommand $encodedLayoutCommand)
$layoutExit = $LASTEXITCODE
$layoutLine = $layoutOutput | Where-Object { "$_" -like 'LAYOUT *' } | Select-Object -First 1
Write-Host "Installed import exit $layoutExit; $layoutLine"
if ($layoutExit -ne 0 -or -not $layoutLine) {
    $failures.Add("Importing the installed module exited $layoutExit.")
}
else {
    $layout = "$layoutLine".Substring(7) | ConvertFrom-Json
    $wantConfig = [System.IO.Path]::GetFullPath((Join-Path $installed 'config'))
    $wantPython = [System.IO.Path]::GetFullPath((Join-Path $installed 'Python'))
    if ($layout.ConfigPath -ne $wantConfig) { $failures.Add("Installed ConfigPath is '$($layout.ConfigPath)', expected '$wantConfig'.") }
    if ($layout.PythonRoot -ne $wantPython) { $failures.Add("Installed PythonRoot is '$($layout.PythonRoot)', expected '$wantPython'.") }
}

# The installer registers the install folder's parent in the Machine PSModulePath, so the module
# can be imported by name in a new session.
$installParent = Split-Path -Path $installed -Parent
$machineModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') -split ';'
if ($machineModulePath -notcontains $installParent) {
    $failures.Add("The Machine PSModulePath does not contain '$installParent'.")
}

$engine = Join-Path $installed 'Python\invoke_ai_engine.py'
& python $engine --help | Out-Null
if ($LASTEXITCODE -ne 0) { $failures.Add("'$engine --help' exited $LASTEXITCODE.") }

# Phase 2: a failing engine fails the installer's self-test.
$stage = Join-Path $WorkRoot 'stage'
New-Item -ItemType Directory -Force -Path $stage | Out-Null
foreach ($file in 'install.ps1', 'setup.py', 'setup.cfg', 'README.md') {
    Copy-Item -LiteralPath (Join-Path $repoRoot $file) -Destination $stage
}
Copy-Item -LiteralPath (Join-Path $repoRoot 'src') -Destination $stage -Recurse
Set-Content -LiteralPath (Join-Path $stage 'src\Python\invoke_ai_engine.py') -Value 'import sys; sys.exit(3)' -Encoding ascii
$bad = Invoke-Installer -Script (Join-Path $stage 'install.ps1') -InstallPath (Join-Path $WorkRoot 'bad\AzureArcFramework') -LogName 'install-bad-engine.log'
if ($bad.ExitCode -ne 1) { $failures.Add("install.ps1 with a failing engine exited $($bad.ExitCode), expected 1.") }
if ($bad.Text -notmatch 'Python self-test failed') { $failures.Add("install.ps1 with a failing engine did not report 'Python self-test failed'.") }

if ($failures.Count -gt 0) {
    Write-Host 'INSTALL SMOKE FAILED:'
    $failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
Write-Host 'INSTALL SMOKE PASSED'
exit 0
