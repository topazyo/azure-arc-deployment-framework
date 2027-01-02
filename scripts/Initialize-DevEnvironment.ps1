[CmdletBinding()]
param (
    [Parameter()]
    [string]$WorkingDirectory,
    [Parameter()]
    [switch]$CreateVirtualEnv,
    [Parameter()]
    [switch]$InstallDependencies,
    [Parameter()]
    [switch]$ConfigureProfile,
    [Parameter()]
    [switch]$Force
)

# Not a param default: Windows PowerShell 5.1 leaves $PSScriptRoot empty there when it runs the script with -File.
if (-not $PSBoundParameters.ContainsKey('WorkingDirectory')) {
    $WorkingDirectory = $PSScriptRoot
}

function Resolve-RepositoryRoot {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    $candidate = $Path
    try {
        $resolved = Resolve-Path -Path $candidate -ErrorAction Stop
        $candidate = $resolved.Path
    }
    catch {
        $candidate = [System.IO.Path]::GetFullPath($candidate)
    }

    if (Test-Path $candidate -PathType Leaf) {
        $candidate = Split-Path -Path $candidate -Parent
    }

    while (-not [string]::IsNullOrWhiteSpace($candidate)) {
        if (Test-Path (Join-Path $candidate "setup.py") -PathType Leaf) {
            return $candidate
        }

        $parent = Split-Path -Path $candidate -Parent
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $candidate) {
            break
        }

        $candidate = $parent
    }

    throw "Invalid working directory. Could not locate repository root from '$Path'."
}

function Get-VirtualEnvironmentPythonPath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$VirtualEnvironmentPath
    )

    $candidates = @(
        (Join-Path $VirtualEnvironmentPath "Scripts\python.exe"),
        (Join-Path $VirtualEnvironmentPath "Scripts\python"),
        (Join-Path $VirtualEnvironmentPath "bin\python")
    )

    foreach ($candidate in $candidates) {
        if (Test-Path $candidate -PathType Leaf) {
            return $candidate
        }
    }

    throw "Virtual environment Python executable was not found under '$VirtualEnvironmentPath'."
}

function Set-ManagedProfileBlock {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ProfilePath,
        [Parameter(Mandatory)]
        [string]$WorkingDirectory
    )

    $profileDirectory = Split-Path -Path $ProfilePath -Parent
    if (-not (Test-Path -LiteralPath $profileDirectory -PathType Container)) {
        New-Item -Path $profileDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    # A path with [ or ] is not found as a wildcard, and New-Item -Force would then empty the profile
    if (-not (Test-Path -LiteralPath $ProfilePath -PathType Leaf)) {
        New-Item -Path $ProfilePath -ItemType File -Force -ErrorAction Stop | Out-Null
    }

    $startMarker = '# >>> Azure Arc Framework Development Profile >>>'
    $endMarker = '# <<< Azure Arc Framework Development Profile <<<'
    # The paths go into single-quoted strings, where a quote is written twice.
    $quotedRoot = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($WorkingDirectory)
    $moduleManifestPath = Join-Path $quotedRoot 'src\PowerShell\AzureArcFramework.psd1'
    $moduleRootPath = Join-Path $quotedRoot 'src\PowerShell'

    $managedBlock = @"
$startMarker
`$env:ArcDevRoot = '$quotedRoot'
# On Windows, an administrator session does not load code from the checkout, which can be on any branch.
if (`$env:OS -eq 'Windows_NT' -and ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host ('Azure Arc Framework: the development module is not loaded in an administrator session. To load it, run: Import-Module "{0}"' -f '$moduleManifestPath')
}
else {
    if (`$env:PSModulePath -notlike '$moduleRootPath*') {
        `$env:PSModulePath = '$moduleRootPath$([System.IO.Path]::PathSeparator)' + `$env:PSModulePath
    }
    Import-Module '$moduleManifestPath' -Force
}
$endMarker
"@

    # Without a BOM, a file whose bytes are valid UTF-8 is read as UTF-8, and another file in the ANSI code page of
    # Windows. Get-Content follows a BOM, whatever -Encoding says.
    $isCore = $PSVersionTable.PSVersion.Major -ge 6
    $readEncoding = 'UTF8'
    try {
        $profileBytes = [System.IO.File]::ReadAllBytes($PSCmdlet.GetUnresolvedProviderPathFromPSPath($ProfilePath))
        [void][System.Text.UTF8Encoding]::new($false, $true).GetString($profileBytes)
    }
    catch [System.Text.DecoderFallbackException] {
        # 0 is the code page of Windows. The user's culture can have another one.
        $readEncoding = if ($isCore) { [System.Text.Encoding]::GetEncoding(0) } else { 'Default' }
    }
    catch {
        # The encoding is not known, so the profile stays as it is
        throw
    }
    $existingContent = Get-Content -LiteralPath $ProfilePath -Raw -Encoding $readEncoding -ErrorAction Stop
    if ($null -eq $existingContent) {
        $existingContent = ''
    }

    $pattern = "(?s)$([regex]::Escape($startMarker)).*?$([regex]::Escape($endMarker))"
    if ($existingContent -match $pattern) {
        # Set-Content ends the file with a new line, so the old one is cut first
        $updatedContent = [regex]::Replace($existingContent.TrimEnd("`r", "`n"), $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $managedBlock })
    }
    elseif ([string]::IsNullOrWhiteSpace($existingContent)) {
        $updatedContent = $managedBlock
    }
    else {
        $updatedContent = $existingContent.TrimEnd("`r", "`n") + "`r`n`r`n" + $managedBlock
    }

    # With the BOM, Windows PowerShell 5.1 and PowerShell 7 both read the file as UTF-8
    $writeEncoding = if ($isCore) { 'utf8BOM' } else { 'UTF8' }
    Set-Content -LiteralPath $ProfilePath -Value $updatedContent -Encoding $writeEncoding -ErrorAction Stop
}

function Initialize-PythonEnvironment {
    [CmdletBinding()]
    param (
        [string]$WorkingDirectory,
        [switch]$Force
    )

    try {
        Write-Information "Initializing Python environment..."
        
        # Check Python installation
        $pythonVersion = python --version 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Python is not installed or not in PATH"
        }
        Write-Information "Found Python: $pythonVersion"

        # Create virtual environment
        $venvPath = Join-Path $WorkingDirectory "venv"
        if (Test-Path $venvPath) {
            if ($Force) {
                Remove-Item $venvPath -Recurse -Force
                Write-Warning "Removed existing virtual environment"
            }
            else {
                Write-Warning "Virtual environment already exists"
                return
            }
        }

        python -m venv $venvPath
        if ($LASTEXITCODE -ne 0) { throw "python -m venv failed with exit code $LASTEXITCODE" }
        Write-Information "Created virtual environment at: $venvPath"

        $venvPython = Get-VirtualEnvironmentPythonPath -VirtualEnvironmentPath $venvPath
        Write-Information "Using virtual environment interpreter at: $venvPython"

        # Install dependencies
        & $venvPython -m pip install -r (Join-Path $WorkingDirectory "requirements.txt")
        if ($LASTEXITCODE -ne 0) { throw "pip install requirements.txt failed with exit code $LASTEXITCODE" }
        & $venvPython -m pip install -e $WorkingDirectory
        if ($LASTEXITCODE -ne 0) { throw "pip install -e failed with exit code $LASTEXITCODE" }
        Write-Information "Installed Python dependencies"
    }
    catch {
        Write-Error "Failed to initialize Python environment: $_"
        throw
    }
}

function Initialize-PowerShellEnvironment {
    [CmdletBinding()]
    param ()

    try {
        # The PowerShell Gallery needs TLS 1.2. The value 0 leaves the choice to Windows, so it stays.
        if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }

        Write-Information "Initializing PowerShell environment..."

        # Install required PowerShell modules
        $modules = @(
            @{Name = 'Pester'; MinimumVersion = '5.3.0'},
            @{Name = 'PSScriptAnalyzer'; MinimumVersion = '1.20.0'},
            @{Name = 'platyPS'; MinimumVersion = '0.14.2'},
            @{Name = 'Az.Accounts'; MinimumVersion = '2.7.0'},
            @{Name = 'Az.ConnectedMachine'; MinimumVersion = '0.4.0'},
            @{Name = 'Az.Monitor'; MinimumVersion = '3.0.0'}
        )

        foreach ($module in $modules) {
            # Get-Module has no -MinimumVersion parameter. In this table, ModuleVersion is the lowest version that is accepted.
            $required = @{ ModuleName = $module.Name; ModuleVersion = $module.MinimumVersion }
            if (-not (Get-Module -ListAvailable -FullyQualifiedName $required)) {
                Write-Information "Installing module: $($module.Name)"
                # Windows ships a Pester with another signer, and without this switch Install-Module refuses the new one.
                # The other modules do not get the switch at all, not even as $false.
                $pesterOnly = if ($module.Name -eq 'Pester') { @{ SkipPublisherCheck = $true } } else { @{} }
                Install-Module -Name $module.Name -MinimumVersion $module.MinimumVersion -Force -AllowClobber @pesterOnly -ErrorAction Stop
            }
            else {
                Write-Verbose "Module already installed: $($module.Name)"
            }
        }
    }
    catch {
        Write-Error "Failed to initialize PowerShell environment: $_"
        throw
    }
}

function Initialize-GitHooks {
    [CmdletBinding()]
    param (
        [string]$WorkingDirectory
    )

    try {
        Write-Information "Initializing Git hooks..."
        
        if ($env:GIT_DIR -or $env:GIT_COMMON_DIR) {
            throw "GIT_DIR or GIT_COMMON_DIR is set, so Git may answer for another repository than '$WorkingDirectory'. No hook was written."
        }
        $customHooksPath = git -C $WorkingDirectory config --get core.hooksPath
        if ($LASTEXITCODE -eq 0) {
            throw "Git's core.hooksPath setting ('$customHooksPath') replaces this repository's hooks folder. No hook was written."
        }

        # In a linked worktree .git is a file, and the hooks folder is the main checkout's. Git prints paths in UTF-8.
        $consoleEncoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
            $prefix, $hooksDir = git -C $WorkingDirectory rev-parse --show-prefix --git-path hooks
        }
        finally {
            [Console]::OutputEncoding = $consoleEncoding
        }
        if ($LASTEXITCODE -ne 0) {
            throw "git rev-parse failed with exit code $LASTEXITCODE. No hook was written."
        }
        if ($prefix) {
            throw "'$WorkingDirectory' is not the root of its Git repository. No hook was written."
        }
        if (-not [System.IO.Path]::IsPathRooted($hooksDir)) {
            $hooksDir = Join-Path $WorkingDirectory $hooksDir
        }
        if (-not (Test-Path $hooksDir)) {
            New-Item -Path $hooksDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }

        # Create pre-commit hook
        $preCommitPath = Join-Path $hooksDir "pre-commit"
        $preCommitPowerShellPath = Join-Path $hooksDir "pre-commit.ps1"

        @'
param(
    [Parameter(Mandatory)]
    [string]$RepositoryRoot
)

$ErrorActionPreference = 'Stop'
$resolvedRoot = (Resolve-Path -Path $RepositoryRoot).Path
Set-Location $resolvedRoot

# README.md, Quickstart step 2 creates venv and does not activate it. $PSScriptRoot is the main checkout's .git/hooks.
$venvPython = if (-not $env:VIRTUAL_ENV) {
    foreach ($root in $resolvedRoot, "$PSScriptRoot/../..") {
        foreach ($name in 'Scripts/python.exe', 'bin/python') {
            Resolve-Path -LiteralPath "$root/venv/$name" -ErrorAction Ignore
        }
    }
}
$python = if ($venvPython) { @($venvPython)[0].Path } else { (Get-Command python).Source }
Write-Host "Using Python: $python"

# The Pester suite is left to CI: it can change the host it runs on (README.md, Quickstart step 3).
Write-Host 'Running Python tests...'
& $python -m pytest tests/Python
if ($LASTEXITCODE -ne 0) {
    throw "Python tests failed with exit code $LASTEXITCODE"
}

Write-Host 'Running PSScriptAnalyzer...'
$findings = Invoke-ScriptAnalyzer -Path './src/PowerShell' -Recurse -Severity Error
if ($findings) {
    $findings | Format-Table Severity, RuleName, ScriptName, Line, Message -AutoSize | Out-String | Write-Host
    throw 'PSScriptAnalyzer found issues'
}

Write-Host 'Running Python linting...'
& $python -m flake8 src/Python
if ($LASTEXITCODE -ne 0) {
    throw "Python linting failed with exit code $LASTEXITCODE"
}
'@ | Set-Content $preCommitPowerShellPath -Encoding UTF8 -ErrorAction Stop

        $shellHook = @'
#!/bin/sh
set -eu

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "${repo_root:-}" ]; then
    repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
fi

if command -v pwsh >/dev/null 2>&1; then
    pwsh -NoProfile -File "$(dirname "$0")/pre-commit.ps1" -RepositoryRoot "$repo_root"
else
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(dirname "$0")/pre-commit.ps1" -RepositoryRoot "$repo_root"
fi
'@
        # Git cannot start a hook that begins with a BOM, and Set-Content -Encoding UTF8 writes one in Windows PowerShell 5.1
        $shellHookPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($preCommitPath)
        [System.IO.File]::WriteAllText($shellHookPath, $shellHook.Replace("`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))

        # Make hook executable
        if ($IsLinux -or $IsMacOS) {
            chmod +x $preCommitPath
        }

        Write-Information "Git hooks initialized"
    }
    catch {
        Write-Error "Failed to initialize Git hooks: $_"
        throw
    }
}

try {
    $WorkingDirectory = Resolve-RepositoryRoot -Path $WorkingDirectory

    # Validate working directory
    if (-not (Test-Path (Join-Path $WorkingDirectory "setup.py"))) {
        throw "Invalid working directory. Please run from repository root."
    }

    # Initialize Python environment
    if ($CreateVirtualEnv) {
        Initialize-PythonEnvironment -WorkingDirectory $WorkingDirectory -Force:$Force
    }

    # Initialize PowerShell environment
    if ($InstallDependencies) {
        Initialize-PowerShellEnvironment
    }

    # New PowerShell sessions of this user run the profile, so it changes only on request
    if ($ConfigureProfile) {
        Set-ManagedProfileBlock -ProfilePath $PROFILE.CurrentUserAllHosts -WorkingDirectory $WorkingDirectory
        Write-Information "Updated PowerShell profile"
    }

    # Initialize Git hooks
    Initialize-GitHooks -WorkingDirectory $WorkingDirectory

    Write-Information "Development environment initialized successfully"
}
catch {
    Write-Error "Failed to initialize development environment: $_"
    exit 1
}