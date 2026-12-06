# Installed module layout (AR-23, PR-47). install.ps1 copied src\Powershell into the module folder
# and src\config to <module>\config, but never src\Python, and the module looked for its config in
# <module>\..\config. An installed module therefore failed to import ("Critical configuration file
# ai_config.json not found.") while the installer exited 0 and printed success, because its
# self-test read this process's PSModulePath and never checked the Python exit code (measured on a
# windows-latest runner, run 47565352917).
#
# These rows build an installed tree with the real Install-PowerShellModule, import it in a child
# process, and pin the module's layout decision, the default engine and patterns paths that follow
# it, and the installer's self-test. Child processes start from $PSHOME (other test files leave a
# global Get-Process stub) through System.Diagnostics.Process with a timeout.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\..\..'))
    $script:SrcRoot = Join-Path $script:RepoRoot 'src\Powershell'

    $script:HostExe = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }

    function script:ConvertTo-QuotedLiteral {
        param([Parameter(Mandatory)][string]$Value)
        "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value) + "'"
    }

    function script:Invoke-Child {
        param([Parameter(Mandatory)][string]$Command, [int]$TimeoutSeconds = 180)
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($script:HostExe,
            "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded")
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $stdOut = $process.StandardOutput.ReadToEndAsync()
        $stdErr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            throw "The child host did not finish within $TimeoutSeconds seconds."
        }
        $process.WaitForExit()
        [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdOut.Result; StdErr = $stdErr.Result }
    }

    # Imports a manifest in a child host and reads the module's resolved roots.
    function script:Get-ChildLayout {
        param([Parameter(Mandatory)][string]$Manifest)
        $command = @"
Import-Module -Name $(ConvertTo-QuotedLiteral $Manifest) -ErrorAction Stop
`$module = Get-Module -Name AzureArcFramework
& `$module { 'LAYOUT ' + ([pscustomobject]@{ ConfigPath = [System.IO.Path]::GetFullPath(`$script:ConfigPath); PythonRoot = [System.IO.Path]::GetFullPath(`$script:PythonRoot) } | ConvertTo-Json -Compress) }
"@
        $result = Invoke-Child -Command $command
        $line = @($result.StdOut -split "\r?\n" | Where-Object { $_ -like 'LAYOUT *' }) | Select-Object -First 1
        [pscustomobject]@{
            ExitCode = $result.ExitCode
            Layout   = if ($line) { $line.Substring(7) | ConvertFrom-Json } else { $null }
            # Console colour escapes and other control characters would break the NUnit XML.
            Detail   = "exit $($result.ExitCode); stderr: $($result.StdErr -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '?')"
        }
    }

    function script:Get-FullPath {
        param([Parameter(Mandatory)][string]$Path)
        [System.IO.Path]::GetFullPath($Path)
    }
}

Describe 'install.ps1 and the installed module layout (AR-23)' {
    BeforeAll {
        # Dot-source install.ps1 for its functions. A missing dot-source guard (base bytes, or a
        # plant) would run its main block here: these shadows stop it at Install-Module or at pip,
        # and the existing -InstallPath refuses the copy without -Force, so nothing is installed
        # and the Machine PSModulePath is never written. An `exit` in a dot-sourced script ends
        # only that script (measured on pwsh 7.6.10), so the checks below still run.
        $script:DotSourceTarget = Join-Path $TestDrive 'dot-source-target'
        [System.IO.Directory]::CreateDirectory($script:DotSourceTarget) | Out-Null
        function Install-Module { throw 'Install-Module is blocked in the installer tests.' }
        function Invoke-Expression { throw 'Invoke-Expression is blocked in the installer tests.' }
        . (Join-Path $script:RepoRoot 'install.ps1') -InstallPath $script:DotSourceTarget 6>$null
        Remove-Item -Path Function:\Install-Module, Function:\Invoke-Expression -ErrorAction SilentlyContinue

        # The real Install-PowerShellModule runs below only when its Machine PSModulePath write
        # sits behind the seam this file mocks.
        $installFunction = Get-Command -Name Install-PowerShellModule -CommandType Function -ErrorAction SilentlyContinue
        $seam = Get-Command -Name Add-InstallPathToMachineModulePath -CommandType Function -ErrorAction SilentlyContinue
        if (-not $installFunction -or -not $seam -or $installFunction.ScriptBlock.ToString() -match 'SetEnvironmentVariable') {
            throw 'install.ps1 does not route the Machine PSModulePath write through Add-InstallPathToMachineModulePath; Install-PowerShellModule is not run.'
        }
        Mock Add-InstallPathToMachineModulePath { }

        $script:Installed = Join-Path $TestDrive 'inst\AzureArcFramework'
        Install-PowerShellModule -InstallPath $script:Installed 6>$null

        function script:New-InstalledCopy {
            param([Parameter(Mandatory)][string]$Destination)
            [System.IO.Directory]::CreateDirectory((Split-Path -Path $Destination -Parent)) | Out-Null
            Microsoft.PowerShell.Management\Copy-Item -LiteralPath $script:Installed -Destination $Destination -Recurse
            $Destination
        }

        function script:Set-StubEngine {
            param([Parameter(Mandatory)][string]$ModuleFolder, [Parameter(Mandatory)][string]$Source)
            [System.IO.File]::WriteAllText((Join-Path $ModuleFolder 'Python\invoke_ai_engine.py'), $Source)
        }
    }

    Context 'Install-PowerShellModule' {
        It 'copies the module, config\ and Python\ into the install path and registers that path once' {
            Join-Path $script:Installed 'AzureArcFramework.psd1' | Should -Exist
            Join-Path $script:Installed 'config\ai_config.json' | Should -Exist
            Join-Path $script:Installed 'config\analysis-patterns.json' | Should -Exist
            Join-Path $script:Installed 'Python\invoke_ai_engine.py' | Should -Exist
            Should -Invoke Add-InstallPathToMachineModulePath -Times 1 -Exactly -Scope Describe -ParameterFilter { $InstallPath -eq $script:Installed }
        }

        It 'refuses an existing install path without -Force and registers nothing' {
            $existing = Join-Path $TestDrive 'existing\AzureArcFramework'
            [System.IO.Directory]::CreateDirectory($existing) | Out-Null

            { Install-PowerShellModule -InstallPath $existing 6>$null } | Should -Throw '*already exists*'
            Should -Invoke Add-InstallPathToMachineModulePath -Times 0 -Exactly
        }

        It 'replaces an earlier install with -Force without nesting config\ or Python\' {
            $target = New-InstalledCopy -Destination (Join-Path $TestDrive 'force\AzureArcFramework')
            [System.IO.File]::WriteAllText((Join-Path $target 'Python\stale.txt'), 'stale')

            Install-PowerShellModule -InstallPath $target -Force 6>$null

            Join-Path $target 'Python\stale.txt' | Should -Not -Exist
            Join-Path $target 'Python\Python' | Should -Not -Exist
            Join-Path $target 'config\config' | Should -Not -Exist
            Join-Path $target 'Python\invoke_ai_engine.py' | Should -Exist
            Join-Path $target 'config\ai_config.json' | Should -Exist
            Should -Invoke Add-InstallPathToMachineModulePath -Times 1 -Exactly -ParameterFilter { $InstallPath -eq $target }
        }

        It 'installs nothing when the script is dot-sourced' {
            $existing = Join-Path $TestDrive 'dot-child-target'
            [System.IO.Directory]::CreateDirectory($existing) | Out-Null
            # Premise: with the guard gone, the main block would stop at this existing folder.
            Test-Path -LiteralPath $existing -PathType Container | Should -BeTrue

            $result = Invoke-Child -Command @"
function Install-Module { throw 'Install-Module is blocked.' }
function Invoke-Expression { throw 'Invoke-Expression is blocked.' }
. $(ConvertTo-QuotedLiteral (Join-Path $script:RepoRoot 'install.ps1')) -InstallPath $(ConvertTo-QuotedLiteral $existing)
'DOT-RETURNED'
"@

            $stdOut = $result.StdOut -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '?'
            $stdOut | Should -Match 'DOT-RETURNED'
            $stdOut | Should -Not -Match 'Installing required PowerShell modules'
        }
    }

    Context 'the module''s layout decision' {
        It 'imports an installed module with config\ and Python\ inside the module folder' {
            $child = Get-ChildLayout -Manifest (Join-Path $script:Installed 'AzureArcFramework.psd1')

            $child.ExitCode | Should -Be 0 -Because $child.Detail
            $child.Layout.ConfigPath | Should -Be (Get-FullPath (Join-Path $script:Installed 'config'))
            $child.Layout.PythonRoot | Should -Be (Get-FullPath (Join-Path $script:Installed 'Python'))
        }

        It 'uses the repository layout when the module folder holds no config\ai_config.json' {
            $root = Join-Path $TestDrive 'nocfg'
            $module = New-InstalledCopy -Destination (Join-Path $root 'AzureArcFramework')
            [System.IO.File]::Delete((Join-Path $module 'config\ai_config.json'))
            [System.IO.Directory]::CreateDirectory((Join-Path $root 'config')) | Out-Null
            [System.IO.Directory]::CreateDirectory((Join-Path $root 'Python')) | Out-Null
            [System.IO.File]::Copy((Join-Path $script:RepoRoot 'src\config\ai_config.json'), (Join-Path $root 'config\ai_config.json'))
            [System.IO.File]::WriteAllText((Join-Path $root 'Python\invoke_ai_engine.py'), '')

            $child = Get-ChildLayout -Manifest (Join-Path $module 'AzureArcFramework.psd1')

            $child.ExitCode | Should -Be 0 -Because $child.Detail
            $child.Layout.ConfigPath | Should -Be (Get-FullPath (Join-Path $root 'config'))
            $child.Layout.PythonRoot | Should -Be (Get-FullPath (Join-Path $root 'Python'))
        }

        It 'keeps Python\ inside an installed module whose engine is missing, never a sibling folder' {
            $root = Join-Path $TestDrive 'nopy-tree'
            $module = New-InstalledCopy -Destination (Join-Path $root 'AzureArcFramework')
            [System.IO.File]::Delete((Join-Path $module 'Python\invoke_ai_engine.py'))
            [System.IO.Directory]::CreateDirectory((Join-Path $root 'Python')) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $root 'Python\invoke_ai_engine.py'), '')

            $child = Get-ChildLayout -Manifest (Join-Path $module 'AzureArcFramework.psd1')

            $child.ExitCode | Should -Be 0 -Because $child.Detail
            $child.Layout.ConfigPath | Should -Be (Get-FullPath (Join-Path $module 'config'))
            $child.Layout.PythonRoot | Should -Be (Get-FullPath (Join-Path $module 'Python'))
        }

        It 'imports the repository module with src\config and src\Python' {
            $child = Get-ChildLayout -Manifest (Join-Path $script:SrcRoot 'AzureArcFramework.psd1')

            $child.ExitCode | Should -Be 0 -Because $child.Detail
            $child.Layout.ConfigPath | Should -Be (Get-FullPath (Join-Path $script:RepoRoot 'src\config'))
            $child.Layout.PythonRoot | Should -Be (Get-FullPath (Join-Path $script:RepoRoot 'src\Python'))
        }
    }

    Context 'Test-Installation' {
        BeforeAll {
            # A space, an ASCII quote and U+2019 (which PowerShell also reads as a single quote).
            $script:SelfTestModule = New-InstalledCopy -Destination (Join-Path $TestDrive ("o'b" + [char]0x2019 + 'r dir\AzureArcFramework'))
        }

        It 'passes an installed module whose import and engine both succeed' {
            Set-StubEngine -ModuleFolder $script:SelfTestModule -Source 'import sys; sys.exit(0)'

            $messages = @(Test-Installation -InstallPath $script:SelfTestModule 6>&1 | ForEach-Object { "$_" })

            $messages | Should -Contain 'PowerShell module installed successfully'
            $messages | Should -Contain 'Python package installed successfully'
        }

        It 'passes when the engine writes to stderr and exits 0' {
            Set-StubEngine -ModuleFolder $script:SelfTestModule -Source "import sys; sys.stderr.write('warning\n'); sys.exit(0)"

            $messages = @(Test-Installation -InstallPath $script:SelfTestModule 6>&1 2>$null | ForEach-Object { "$_" })

            $messages | Should -Contain 'Python package installed successfully'
        }

        It 'fails when the installed module does not import' {
            $module = New-InstalledCopy -Destination (Join-Path $TestDrive 'noconfig\AzureArcFramework')
            [System.IO.Directory]::Delete((Join-Path $module 'config'), $true)
            Set-StubEngine -ModuleFolder $module -Source 'import sys; sys.exit(0)'

            { Test-Installation -InstallPath $module 6>$null } | Should -Throw 'PowerShell module self-test failed*'
        }

        It 'fails when the engine exits non-zero, naming the exit code' {
            Set-StubEngine -ModuleFolder $script:SelfTestModule -Source 'import sys; sys.exit(3)'

            { Test-Installation -InstallPath $script:SelfTestModule 6>$null } | Should -Throw 'Python self-test failed*exited 3*'
        }

        It 'fails when the installed module has no engine' {
            $module = New-InstalledCopy -Destination (Join-Path $TestDrive 'noengine\AzureArcFramework')
            [System.IO.File]::Delete((Join-Path $module 'Python\invoke_ai_engine.py'))

            { Test-Installation -InstallPath $module 6>$null 2>$null } | Should -Throw 'Python self-test failed*exited*'
        }

        It 'fails when python is not on PATH' {
            Set-StubEngine -ModuleFolder $script:SelfTestModule -Source 'import sys; sys.exit(0)'
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'python' }

            { Test-Installation -InstallPath $script:SelfTestModule 6>$null } | Should -Throw 'Python self-test failed: python was not found*'
            Should -Invoke Get-Command -Times 1 -Exactly -ParameterFilter { $Name -eq 'python' }
        }
    }
}

Describe 'module defaults that follow the resolved layout (AR-23)' {
    BeforeAll {
        # Imported here, not file-wide, so a module that fails to import fails these rows by name.
        Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force

        $script:EngineRoot = Join-Path $TestDrive 'engine-root'
        [System.IO.Directory]::CreateDirectory($script:EngineRoot) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $script:EngineRoot 'invoke_ai_engine.py'), '')
        $script:EmptyRoot = Join-Path $TestDrive 'empty-root'
        [System.IO.Directory]::CreateDirectory($script:EmptyRoot) | Out-Null

        # Workflow stand-ins (as in AI.Coverage.Tests.ps1), so one action runs and its outcome is sent.
        $script:Fixtures = Join-Path $TestDrive 'workflow'
        [System.IO.Directory]::CreateDirectory($script:Fixtures) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'ConvertTo-AIFeatures-ok.ps1'), @'
param($InputData, [string]$LogPath, $FeatureDefinition)
@([PSCustomObject]@{ cpu = 0.4; memory = 0.2; error_count = 0 })
'@)
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'Get-AIRecommendations-empty.ps1'), @'
param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
@()
'@)
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'Find-IssuePatterns-one.ps1'), @'
param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
@([PSCustomObject]@{
    MatchedIssueId          = 'ServiceRestartLoop'
    PatternSeverity         = 'High'
    SuggestedRemediationId  = 'REM_RestartService_Generic'
    MatchedIssueDescription = 'Service restart loop detected'
})
'@)
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'Start-RemediationAction-ok.ps1'), @'
param($ApprovedAction, [string]$LogPath)
[PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Succeeded'; Output = 'ok'; Errors = @() }
'@)
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'Get-ValidationStep-one.ps1'), @'
param($RemediationAction, $ValidationRulesPath, [string]$LogPath)
@([PSCustomObject]@{ StepId = 'VS-001'; ValidationScript = 'Test-ServiceRunning'; Parameters = @{} })
'@)
        [System.IO.File]::WriteAllText((Join-Path $script:Fixtures 'Test-RemediationResult-ok.ps1'), @'
param($ValidationSteps, $RemediationActionResult, [string]$LogPath)
[PSCustomObject]@{ OverallValidationStatus = 'Succeeded'; Success = $true; Details = @() }
'@)
    }

    BeforeEach {
        $script:SavedRoots = InModuleScope $script:ModuleName { @{ ConfigPath = $script:ConfigPath; PythonRoot = $script:PythonRoot } }
    }

    AfterEach {
        InModuleScope $script:ModuleName -Parameters @{ Saved = $script:SavedRoots } {
            param($Saved)
            $script:ConfigPath = $Saved.ConfigPath
            $script:PythonRoot = $Saved.PythonRoot
        }
    }

    It 'Get-PredictiveInsights looks for its default engine under the module''s PythonRoot' {
        Mock Write-Log -ModuleName $script:ModuleName { }
        InModuleScope $script:ModuleName -Parameters @{ Root = $script:EmptyRoot } { param($Root) $script:PythonRoot = $Root }
        $expected = "'" + (Join-Path $script:EmptyRoot 'invoke_ai_engine.py') + "'"

        { Get-PredictiveInsights -ServerName 'LAYOUT-SRV' -PythonExecutable 'arc-no-such-python' } | Should -Throw 'AI Engine script not found.'
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Message.Contains($expected) }
    }

    It 'Start-AIRemediationWorkflow sends telemetry to the engine under the module''s PythonRoot' {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Start-Process -ModuleName $script:ModuleName {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"layout"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        InModuleScope $script:ModuleName -Parameters @{ Root = $script:EngineRoot } { param($Root) $script:PythonRoot = $Root }
        $expectedEngine = '"' + (Join-Path $script:EngineRoot 'invoke_ai_engine.py') + '"'

        # Start-AIRemediationWorkflow is not exported; call it inside the module. In module mode it
        # reads an unset $script:StartAIRemediationWorkflowRoot under StrictMode unless
        # -ScriptRootOverride is given (pre-existing; its revival is PR-50, D-9).
        $result = InModuleScope $script:ModuleName -Parameters @{
            Fixtures = $script:Fixtures; Log = (Join-Path $TestDrive 'wf_layout.log'); AIRoot = (Join-Path $script:SrcRoot 'AI')
        } {
            param($Fixtures, $Log, $AIRoot)
            Start-AIRemediationWorkflow `
                -ScriptRootOverride         $AIRoot `
                -InputData                  @([PSCustomObject]@{ ServerName = 'LAYOUT-SRV'; cpu_usage = 0.7 }) `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    (Join-Path $Fixtures 'ConvertTo-AIFeatures-ok.ps1') `
                -GetAIRecommendationsPath   (Join-Path $Fixtures 'Get-AIRecommendations-empty.ps1') `
                -FindIssuePatternsPath      (Join-Path $Fixtures 'Find-IssuePatterns-one.ps1') `
                -GetRemediationActionPath   (Join-Path $Fixtures 'Get-RemediationAction-missing.ps1') `
                -StartRemediationActionPath (Join-Path $Fixtures 'Start-RemediationAction-ok.ps1') `
                -GetValidationStepPath      (Join-Path $Fixtures 'Get-ValidationStep-one.ps1') `
                -TestRemediationResultPath  (Join-Path $Fixtures 'Test-RemediationResult-ok.ps1') `
                -EnableRemediationTelemetry `
                -PythonExecutable           'python' `
                -LogPath                    $Log
        }

        $result.ActionsExecutedCount | Should -Be 1
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $ArgumentList[0] -eq $expectedEngine }
    }

    It 'Invoke-TroubleshootingAnalysis reads its default patterns file from the module''s ConfigPath' {
        InModuleScope $script:ModuleName -Parameters @{ Root = $script:EmptyRoot } { param($Root) $script:ConfigPath = $Root }
        $expected = Join-Path $script:EmptyRoot 'analysis-patterns.json'

        $analysis = InModuleScope $script:ModuleName {
            Invoke-TroubleshootingAnalysis -Data @(@{ Phase = 'SystemState'; Data = @{} }, @{ Phase = 'ArcDiagnostics'; Data = @{} })
        }

        $analysis.Error | Should -BeLike "Failed to load analysis patterns from '$expected':*"
    }
}
