# The PowerShell profile block of scripts/Initialize-DevEnvironment.ps1 (AR-121). The functions are loaded from the
# script's AST. The rows that run the whole script give it a test repository and replace $PROFILE.

Describe 'Initialize-DevEnvironment profile block' {
    BeforeAll {
        $script:setupScript = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../../scripts/Initialize-DevEnvironment.ps1')).ProviderPath
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:setupScript, [ref]$null, [ref]$null)
        foreach ($wanted in 'Set-ManagedProfileBlock', 'Initialize-PowerShellEnvironment') {
            $function = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $wanted
                }, $false)
            . ([scriptblock]::Create($function.Extent.Text))
        }

        # Git sets some of these for a hook. They are cleared, so that the script uses the test repositories.
        $savedEnvironment = @{}
        foreach ($variable in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_CONFIG_GLOBAL', 'GIT_CEILING_DIRECTORIES') {
            $savedEnvironment[$variable] = [Environment]::GetEnvironmentVariable($variable)
            Set-Item -Path "env:$variable" -Value $null
        }
        $env:GIT_CEILING_DIRECTORIES = $TestDrive
        $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'gitconfig'

        # A checkout whose module only says that it was imported.
        function New-TestCheckout([string]$Name) {
            $root = Join-Path $TestDrive $Name
            $module = Join-Path $root 'src/Powershell'
            [void][System.IO.Directory]::CreateDirectory($module)
            Set-Content -LiteralPath (Join-Path $module 'AzureArcFramework.psm1') -Value "Write-Host 'module imported'"
            New-ModuleManifest -Path (Join-Path $module 'AzureArcFramework.psd1') -RootModule 'AzureArcFramework.psm1'
            Set-Content -LiteralPath (Join-Path $root 'setup.py') -Value ''
            $root
        }

        # Runs a profile file that holds the block in a new session, and returns what the session prints.
        function Invoke-ProfileBlock([string]$Root, [string]$Shell, [scriptblock]$Edit = { $args[0] }) {
            $file = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
            Set-ManagedProfileBlock -ProfilePath $file -WorkingDirectory $Root
            $text = & $Edit (Get-Content -LiteralPath $file -Raw)
            $text += "`r`nWrite-Host `"checkout on PSModulePath: `$(`$env:PSModulePath -like '*$([System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Root))*')`""
            # With a byte order mark: Windows PowerShell reads a script without one in the ANSI code page.
            [System.IO.File]::WriteAllText($file, $text, [System.Text.UTF8Encoding]::new($true))
            & $Shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file | ForEach-Object { "$_" }
        }

        function Get-Hint([string]$Root) {
            $manifest = (Get-ChildItem -LiteralPath $Root -Recurse -Filter '*.psd1').FullName
            "Azure Arc Framework: the development module is not loaded in an administrator session. To load it, run: Import-Module `"$manifest`""
        }

        $identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        $script:elevated = $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $script:startMarker = '# >>> Azure Arc Framework Development Profile >>>'
    }

    AfterAll {
        foreach ($variable in $savedEnvironment.Keys) {
            Set-Item -Path "env:$variable" -Value $savedEnvironment[$variable]
        }
    }

    Context 'the script' {
        BeforeAll {
            # The real profile must stay as it is, which also shows that the script used the replaced $PROFILE.
            function Get-RealProfileState {
                $file = $global:PROFILE.CurrentUserAllHosts
                if (Test-Path -LiteralPath $file) { (Get-FileHash -LiteralPath $file).Hash } else { 'no file' }
            }
            $realProfile = Get-RealProfileState
        }

        AfterEach { Get-RealProfileState | Should -Be $realProfile }

        BeforeEach {
            $repository = New-TestCheckout "repository-$([guid]::NewGuid())"
            git init -q --template= $repository
            $testProfile = Join-Path $repository 'profile.ps1'
            Set-Content -LiteralPath $testProfile -Value '# mine'
            $PROFILE = [pscustomobject]@{ CurrentUserAllHosts = $testProfile }
            # Every module is there already, so nothing is installed. Install-Module is mocked first: PowerShell
            # cannot load the module that holds it while Get-Module is mocked.
            Mock Install-Module { throw 'a module install was started' }
            Mock Get-Module { [pscustomobject]@{ Name = $Name } } -ParameterFilter { $ListAvailable }
        }

        It 'leaves the profile alone when it is run with <Case>' -ForEach @(
            @{ Case = 'no switch'; Switches = @{}; ModuleChecks = 0 }
            @{ Case = '-InstallDependencies'; Switches = @{ InstallDependencies = $true }; ModuleChecks = 6 }
        ) {
            & $script:setupScript -WorkingDirectory $repository @Switches
            Get-Content -LiteralPath $testProfile | Should -Be '# mine'
            Should -Invoke Get-Module -Times $ModuleChecks -Exactly -ParameterFilter { $ListAvailable }
            # The last step of the script ran.
            Join-Path $repository '.git/hooks/pre-commit' | Should -Exist
        }

        It 'adds the block to the profile when it is run with <Case>' -ForEach @(
            @{ Case = '-ConfigureProfile alone'; Switches = @{ ConfigureProfile = $true } }
            @{ Case = '-ConfigureProfile and -InstallDependencies'; Switches = @{ ConfigureProfile = $true; InstallDependencies = $true } }
        ) {
            & $script:setupScript -WorkingDirectory $repository @Switches
            $lines = Get-Content -LiteralPath $testProfile
            $lines | Should -Contain '# mine'
            $lines | Should -Contain $script:startMarker
            Join-Path $repository '.git/hooks/pre-commit' | Should -Exist
        }
    }

    Context 'the block' {
        It 'only prints a hint in an administrator session of <Shell>' -ForEach @(
            @{ Shell = 'pwsh' }
            @{ Shell = 'powershell' }
        ) {
            $script:elevated | Should -BeTrue -Because 'this row needs an elevated runner'
            $root = New-TestCheckout "elevated-$Shell"
            Invoke-ProfileBlock -Root $root -Shell $Shell | Should -Be @((Get-Hint $root), 'checkout on PSModulePath: False')
        }

        # The runner is elevated, so the block is asked about a role that the user does not have.
        It 'imports the module in another session of <Shell>' -ForEach @(
            @{ Shell = 'pwsh' }
            @{ Shell = 'powershell' }
        ) {
            $root = New-TestCheckout "standard-$Shell"
            $asGuest = {
                $args[0] | Should -Match '::Administrator\)'
                $args[0].Replace('::Administrator)', '::Guest)')
            }
            Invoke-ProfileBlock -Root $root -Shell $Shell -Edit $asGuest | Should -Be @('module imported', 'checkout on PSModulePath: True')
        }

        # Linux and macOS have no OS variable, and the Windows role check throws there.
        It 'imports the module without the role check when the OS variable is not Windows_NT' {
            $script:elevated | Should -BeTrue -Because 'this row needs an elevated runner'
            $root = New-TestCheckout 'no-os'
            Invoke-ProfileBlock -Root $root -Shell 'pwsh' -Edit { "`$env:OS = 'other'`r`n" + $args[0] } |
                Should -Be @('module imported', 'checkout on PSModulePath: True')
        }

        # PowerShell reads the typographic apostrophe as a quote too.
        It 'works for a checkout whose path has a typographic apostrophe' {
            $root = New-TestCheckout "o$([char]0x2019)brien"
            Invoke-ProfileBlock -Root $root -Shell 'pwsh' -Edit { $args[0].Replace('::Administrator)', '::Guest)') } |
                Should -Be @('module imported', 'checkout on PSModulePath: True')
        }

        It 'works for a checkout whose path has an apostrophe' {
            $script:elevated | Should -BeTrue -Because 'this row needs an elevated runner'
            $root = New-TestCheckout "o'brien"
            Invoke-ProfileBlock -Root $root -Shell 'pwsh' | Should -Be @((Get-Hint $root), 'checkout on PSModulePath: False')
            Invoke-ProfileBlock -Root $root -Shell 'pwsh' -Edit { $args[0].Replace('::Administrator)', '::Guest)') } |
                Should -Be @('module imported', 'checkout on PSModulePath: True')
        }

        It 'keeps the profile when its path has square brackets' {
            $folder = Join-Path $TestDrive 'Documents [EU]'
            [void][System.IO.Directory]::CreateDirectory($folder)
            $file = Join-Path $folder 'profile.ps1'
            [System.IO.File]::WriteAllText($file, '# mine')
            Set-ManagedProfileBlock -ProfilePath $file -WorkingDirectory $TestDrive
            $lines = [System.IO.File]::ReadAllLines($file)
            $lines | Should -Contain '# mine'
            $lines | Should -Contain $script:startMarker
        }

        It 'replaces an older block and keeps the other lines' {
            $file = Join-Path $TestDrive 'older-profile.ps1'
            Set-Content -LiteralPath $file -Value @('# before', $script:startMarker, "Import-Module 'older'", '# <<< Azure Arc Framework Development Profile <<<', '# after')
            Set-ManagedProfileBlock -ProfilePath $file -WorkingDirectory (New-TestCheckout 'older')
            $lines = Get-Content -LiteralPath $file
            $lines[0] | Should -Be '# before'
            $lines[-1] | Should -Be '# after'
            @($lines -eq $script:startMarker).Count | Should -Be 1
            $lines | Should -Not -Contain "Import-Module 'older'"
        }
    }

    Context 'the module check' {
        BeforeAll { $savedModulePath = $env:PSModulePath }

        AfterEach { $env:PSModulePath = $savedModulePath }

        It 'installs only the modules that are missing or too old' {
            Mock Install-Module { }
            $modules = Join-Path $TestDrive 'modules'
            # At the lowest version, too old, newer, an old and a new version, and a number that sorts lower as text.
            # Az.ConnectedMachine is missing.
            $installed = @{ 'Pester' = '5.3.0'; 'PSScriptAnalyzer' = '1.19.9'; 'platyPS' = '1.0.0'; 'Az.Accounts' = '1.0.0', '5.0.0'; 'Az.Monitor' = '10.1.0' }
            foreach ($name in $installed.Keys) {
                foreach ($version in $installed[$name]) {
                    $folder = Join-Path $modules "$name/$version"
                    [void][System.IO.Directory]::CreateDirectory($folder)
                    New-ModuleManifest -Path (Join-Path $folder "$name.psd1") -ModuleVersion $version
                }
            }
            $env:PSModulePath = $modules
            Initialize-PowerShellEnvironment
            Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter { $Name -eq 'PSScriptAnalyzer' -and $MinimumVersion -eq '1.20.0' }
            Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter { $Name -eq 'Az.ConnectedMachine' -and $MinimumVersion -eq '0.4.0' }
            Should -Invoke Install-Module -Times 2 -Exactly
        }
    }

    # The mocks write an error as the command does: it stops the caller only with -ErrorAction Stop.
    Context 'a failed step' {
        It 'stops when the profile <Step> fails' -ForEach @(
            @{ Step = 'folder creation'; Command = 'New-Item'; Filter = { $ItemType -eq 'Directory' }; Existing = 'nothing' }
            @{ Step = 'file creation'; Command = 'New-Item'; Filter = { $ItemType -eq 'File' }; Existing = 'folder' }
            @{ Step = 'read'; Command = 'Get-Content'; Filter = { $LiteralPath -like '*profile.ps1' }; Existing = 'file' }
            @{ Step = 'write'; Command = 'Set-Content'; Filter = { $true }; Existing = 'file' }
        ) {
            $folder = Join-Path $TestDrive "failed-$Command-$Existing"
            $file = Join-Path $folder 'profile.ps1'
            if ($Existing -ne 'nothing') { [void][System.IO.Directory]::CreateDirectory($folder) }
            if ($Existing -eq 'file') { [System.IO.File]::WriteAllText($file, '# mine') }
            Mock $Command {
                $action = if ($PesterBoundParameters.ContainsKey('ErrorAction')) { $PesterBoundParameters['ErrorAction'] } else { 'Continue' }
                Write-Error 'the step failed' -ErrorAction $action
            } -ParameterFilter $Filter
            $ErrorActionPreference = 'Continue'
            { Set-ManagedProfileBlock -ProfilePath $file -WorkingDirectory $TestDrive 2>$null } | Should -Throw -ExpectedMessage 'the step failed'
            Should -Invoke $Command -Times 1 -Exactly -ParameterFilter $Filter
        }

        It 'stops when a module install fails' {
            $PROFILE = [pscustomobject]@{ CurrentUserAllHosts = Join-Path $TestDrive 'install/profile.ps1' }
            Mock Install-Module {
                $action = if ($PesterBoundParameters.ContainsKey('ErrorAction')) { $PesterBoundParameters['ErrorAction'] } else { 'Continue' }
                Write-Error 'the step failed' -ErrorAction $action
            }
            Mock Get-Module { } -ParameterFilter { $ListAvailable }
            $ErrorActionPreference = 'Continue'
            { Initialize-PowerShellEnvironment 2>$null } | Should -Throw -ExpectedMessage 'the step failed'
            Should -Invoke Install-Module -Times 1 -Exactly
        }
    }
}
