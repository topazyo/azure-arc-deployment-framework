[CmdletBinding()]
param (
    [Parameter()]
    [switch]$Dev,
    [Parameter()]
    [switch]$Force,
    [Parameter()]
    [string]$InstallPath = "$env:ProgramFiles\WindowsPowerShell\Modules\AzureArcFramework"
)

function Install-Dependencies {
    param (
        [switch]$Dev
    )

    # The PowerShell Gallery needs TLS 1.2. The value 0 leaves the choice to Windows, so it stays.
    if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }

    Write-Host "Installing required PowerShell modules..."
    $modules = @(
        @{Name = 'Az.Accounts'; Version = '2.7.0'},
        @{Name = 'Az.ConnectedMachine'; Version = '0.4.0'},
        @{Name = 'Az.Monitor'; Version = '3.0.0'}
    )

    foreach ($module in $modules) {
        if (-not (Get-Module -ListAvailable -Name $module.Name)) {
            Install-Module -Name $module.Name -RequiredVersion $module.Version -Force -ErrorAction Stop
        }
    }

    if ($Dev) {
        Write-Host "Installing development dependencies..."
        # Windows ships Pester 3.4.0, and the tests need 5.3.0 or later. The two have different signers, so without
        # -SkipPublisherCheck Install-Module refuses the new one.
        if (-not (Get-Module -ListAvailable -FullyQualifiedName @{ ModuleName = 'Pester'; ModuleVersion = '5.3.0' })) {
            Install-Module -Name Pester -MinimumVersion 5.3.0 -Force -SkipPublisherCheck -ErrorAction Stop
        }

        $devModules = @(
            'PSScriptAnalyzer',
            'platyPS'
        )
        foreach ($module in $devModules) {
            if (-not (Get-Module -ListAvailable -Name $module)) {
                Install-Module -Name $module -Force -ErrorAction Stop
            }
        }
    }
}

function Install-PythonComponents {
    param (
        [switch]$Dev
    )

    Write-Host "Installing Python components..."
    $pythonCmd = if ($Dev) { "pip install -e .[dev]" } else { "pip install ." }
    
    try {
        Push-Location $PSScriptRoot
        Invoke-Expression $pythonCmd
    }
    finally {
        Pop-Location
    }
}

function Install-PowerShellModule {
    param (
        [string]$InstallPath,
        [switch]$Force
    )

    Write-Host "Installing PowerShell module..."
    
    # Create module directory if it doesn't exist
    if (-not (Test-Path $InstallPath)) {
        New-Item -Path $InstallPath -ItemType Directory -Force | Out-Null
    }
    elseif ($Force) {
        Remove-Item -Path $InstallPath\* -Recurse -Force
    }
    else {
        throw "Module directory already exists. Use -Force to overwrite."
    }

    # Copy module files
    Copy-Item -Path "$PSScriptRoot\src\PowerShell\*" -Destination $InstallPath -Recurse
    
    # Copy configuration files and the Python engine; the module finds both under its own folder
    # once installed (AR-23).
    Copy-Item -Path "$PSScriptRoot\src\Config" -Destination $InstallPath -Recurse
    Copy-Item -Path "$PSScriptRoot\src\Python" -Destination $InstallPath -Recurse

    Add-InstallPathToMachineModulePath -InstallPath $InstallPath
}

function Add-InstallPathToMachineModulePath {
    param (
        [Parameter(Mandatory)]
        [string]$InstallPath
    )

    # Update PSModulePath if needed
    $modulePath = [Environment]::GetEnvironmentVariable("PSModulePath", "Machine")
    $installPathParent = Split-Path $InstallPath -Parent
    if ($modulePath -notlike "*$installPathParent*") {
        [Environment]::SetEnvironmentVariable(
            "PSModulePath",
            "$modulePath;$installPathParent",
            "Machine"
        )
    }
}

function Test-Installation {
    param (
        [Parameter(Mandatory)]
        [string]$InstallPath
    )

    Write-Host "Testing installation..."

    # Import the installed manifest in a new process of this edition. The import is what fails when
    # the module cannot find its config (AR-23); Get-Module -ListAvailable read this process's
    # PSModulePath, which the Machine update does not change. CodeGeneration escapes every character
    # PowerShell reads as a single quote, including the typographic ones.
    $manifest = Join-Path $InstallPath 'AzureArcFramework.psd1'
    $hostExe = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }
    $quotedManifest = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($manifest)
    # The child's own messages go to the console, not into the error text: they carry console
    # colour escape sequences.
    & $hostExe -NoProfile -NonInteractive -Command "Import-Module -Name '$quotedManifest' -ErrorAction Stop" | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "PowerShell module self-test failed: importing '$manifest' exited $LASTEXITCODE."
    }
    Write-Host "PowerShell module installed successfully" -ForegroundColor Green

    # The engine puts its parent folder on sys.path and imports the Python package from there;
    # --help loads every import and exits 0.
    if (-not (Get-Command -Name python -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "Python self-test failed: python was not found on PATH."
    }
    $engine = Join-Path $InstallPath 'Python\invoke_ai_engine.py'
    & python $engine --help | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Python self-test failed: '$engine --help' exited $LASTEXITCODE."
    }
    Write-Host "Python package installed successfully" -ForegroundColor Green
}

# Dot-sourcing this script loads the functions above and installs nothing (the tests rely on it).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        # Install dependencies
        Install-Dependencies -Dev:$Dev

        # Install Python components
        Install-PythonComponents -Dev:$Dev

        # Install PowerShell module
        Install-PowerShellModule -InstallPath $InstallPath -Force:$Force

        # Test installation; a failed self-test throws and the install exits 1.
        Test-Installation -InstallPath $InstallPath

        Write-Host "Installation completed successfully" -ForegroundColor Green
    }
    catch {
        Write-Error "Installation failed: $_"
        exit 1
    }
}