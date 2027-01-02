# tests/Powershell/unit/DevSetup.TwoShells.Tests.ps1
#
# The development setup in Windows PowerShell 5.1 and in PowerShell 7: the Git hook that
# scripts/Initialize-DevEnvironment.ps1 writes, the defaults of that script and of
# scripts/Build-Documentation.ps1 under -File, and the change to a PowerShell profile. The child takes
# the functions and the default lines out of the scripts with the parser. Each commit is a real one in a
# scratch repository, with stand-ins for python and for Invoke-ScriptAnalyzer. Each profile is a file in
# the test folder.

BeforeDiscovery {
    $shells = @(
        @{ Shell = 'Desktop'; Major = 5 }
        @{ Shell = 'Core'; Major = 7 }
    )
}

Describe 'the development setup in <Shell>' -ForEach $shells {
    BeforeAll {
        $repoRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..'))
        . ([System.IO.Path]::Combine($repoRoot, 'tests', 'Powershell', '_support', 'Invoke-InBothShells.ps1'))

        $shared = @'
param([string]$RepoRoot)
$ErrorActionPreference = 'Continue'
$here = (Get-Location).ProviderPath
$self = (Get-Process -Id $PID).Path
$utf8 = New-Object System.Text.UTF8Encoding $false
function Get-Ast([string]$Name) {
    [System.Management.Automation.Language.Parser]::ParseFile([System.IO.Path]::Combine($RepoRoot, 'scripts', $Name), [ref]$null, [ref]$null)
}
function Get-FunctionText([string]$Name) {
    (Get-Ast 'Initialize-DevEnvironment.ps1').Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true).Extent.Text
}
# PowerShell 7 colors an error, and Pester cannot write its report when a failure message holds a control character.
function Get-PlainText([string]$Text) { $Text -replace '\x1B\[[0-9;]*m' -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]' }

'@
        function Invoke-Child([string]$Name, [string]$Text) {
            $script = [System.IO.Path]::Combine($TestDrive, "$Shell-$Name.ps1")
            [System.IO.File]::WriteAllText($script, $shared + $Text)
            $run = Invoke-InBothShells -ScriptPath $script -WorkingDirectory ([System.IO.Path]::Combine($TestDrive, "$Shell-$Name")) -Argument @{ RepoRoot = $repoRoot } -Shell $Shell -TimeoutSeconds 300
            if ($run.Edition -ne $Shell -or ([version]($run.Version -replace '-.*')).Major -ne $Major) { throw "The $Name child ran in $($run.Edition) $($run.Version)." }
            if ($null -eq $run.Result -or $null -ne $run.Error) { throw "The $Name child failed: $($run.Error)" }
            $run.Result
        }
    }

    Context 'the Git hook' {
        BeforeAll {
            $results = Invoke-Child 'hook' @'
. ([scriptblock]::Create((Get-FunctionText 'Initialize-GitHooks')))
foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'VIRTUAL_ENV') { Remove-Item -Path "env:$name" -ErrorAction Ignore }
$env:GIT_CEILING_DIRECTORIES = $here
$env:GIT_CONFIG_GLOBAL = "$here\gitconfig"
[System.IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, "[user]`nname = test`nemail = test@example.invalid`n")

# The hook runs pytest, Invoke-ScriptAnalyzer and flake8. The stand-ins write a line each.
$null = [System.IO.Directory]::CreateDirectory("$here\tools")
$null = [System.IO.Directory]::CreateDirectory("$here\modules\PSScriptAnalyzer")
[System.IO.File]::WriteAllText("$here\tools\python.cmd", "@>>`"%HOOK_LOG%`" echo python %*`r`n@exit /b 0`r`n")
[System.IO.File]::WriteAllText("$here\modules\PSScriptAnalyzer\PSScriptAnalyzer.psm1", @"
function Invoke-ScriptAnalyzer(`$Path, [switch]`$Recurse, `$Severity) {
    [System.IO.File]::AppendAllText(`$env:HOOK_LOG, "analyzer in `$(`$PSVersionTable.PSEdition)``r``n")
    if (`$env:HOOK_FINDING) { [pscustomobject]@{ Severity = 'Error'; RuleName = 'rule'; ScriptName = 'file'; Line = 1; Message = 'text' } }
}
"@)

function New-Repository([string]$Path) {
    git init -q --template= $Path
    try { Initialize-GitHooks -WorkingDirectory $Path 2>$null } catch { @{ Case = 'error'; Text = [string]$_ } }
}

$pwsh = (Get-Command -Name pwsh.exe -CommandType Application)[0].Source
$documents = [System.Environment]::GetFolderPath('MyDocuments')
# The stand-in module comes first, and each shell finds its own modules after it.
$modules = @{
    'pwsh'    = "$here\modules;$documents\PowerShell\Modules;$env:ProgramFiles\PowerShell\Modules;$([System.IO.Path]::GetDirectoryName($pwsh))\Modules"
    'no pwsh' = "$here\modules;$env:windir\System32\WindowsPowerShell\v1.0\Modules"
}
$paths = @{ 'pwsh' = "$here\tools;$env:PATH" }
$paths['no pwsh'] = @($paths['pwsh'] -split ';' | Where-Object { $_ -and -not [System.IO.File]::Exists([System.IO.Path]::Combine($_, 'pwsh.exe')) }) -join ';'
foreach ($path in 'pwsh', 'no pwsh') {
    foreach ($finding in '', 'yes') {
        $case = if ($finding) { "$path, finding" } else { $path }
        $repository = "$here\$case"
        New-Repository $repository
        $saved = $env:PATH, $env:PSModulePath, $env:PSExecutionPolicyPreference
        $env:HOOK_LOG = "$here\$case.log"
        $env:HOOK_FINDING = $finding
        $env:PATH = $paths[$path]
        $env:PSModulePath = $modules[$path]
        # Without -ExecutionPolicy in the hook, this value refuses the script.
        if ($path -eq 'no pwsh') { $env:PSExecutionPolicyPreference = 'Restricted' }
        $found = [bool]@(where.exe pwsh.exe 2>$null).Count
        $null = git -C $repository commit -q --allow-empty -m test 2>&1
        $code = $LASTEXITCODE
        $env:PATH, $env:PSModulePath, $env:PSExecutionPolicyPreference = $saved
        $null = git -C $repository rev-parse -q --verify HEAD 2>&1
        $log = if ([System.IO.File]::Exists($env:HOOK_LOG)) { @([System.IO.File]::ReadAllLines($env:HOOK_LOG) | ForEach-Object { $_.TrimEnd() }) } else { @() }
        @{ Case = $case; PwshFound = $found; Accepted = $code -eq 0; Committed = $LASTEXITCODE -eq 0; Log = $log }
    }
}

@{ Case = 'bytes'; Bytes = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("$here\pwsh\.git\hooks\pre-commit")) }

# The process stays in its folder, so .NET resolves a relative path against another folder than PowerShell does.
$null = [System.IO.Directory]::CreateDirectory("$here\sub")
Set-Location -LiteralPath "$here\sub"
New-Repository 'relative'
@{ Case = 'relative'; InPlace = [System.IO.File]::Exists("$here\sub\relative\.git\hooks\pre-commit") }
'@
        }

        It 'H1 is a file without a BOM and without CR, in <Shell>' {
            $bytes = [System.Convert]::FromBase64String(@($results | Where-Object Case -EQ 'bytes')[0].Bytes)
            [System.Text.Encoding]::ASCII.GetString($bytes, 0, 10) | Should -BeExactly "#!/bin/sh`n"
            $bytes | Should -Not -Contain 13
            $bytes[-1] | Should -Be 10
        }

        It 'H2 lets a commit through with <Case> on PATH, and runs the checks in <Runs>, in <Shell>' -ForEach @(
            @{ Case = 'pwsh'; Found = $true; Runs = 'Core' }
            @{ Case = 'no pwsh'; Found = $false; Runs = 'Desktop' }
        ) {
            $commit = @($results | Where-Object Case -EQ $Case)[0]
            $commit.PwshFound | Should -Be $Found
            $commit.Log | Should -Be @('python -m pytest tests/Python', "analyzer in $Runs", 'python -m flake8 src/Python')
            $commit.Accepted | Should -BeTrue
            $commit.Committed | Should -BeTrue
        }

        It 'H3 stops a commit when the analyzer has a finding, with <Case> on PATH, in <Shell>' -ForEach @(
            @{ Case = 'pwsh'; Runs = 'Core' }
            @{ Case = 'no pwsh'; Runs = 'Desktop' }
        ) {
            $commit = @($results | Where-Object Case -EQ "$Case, finding")[0]
            $commit.Log | Should -Be @('python -m pytest tests/Python', "analyzer in $Runs")
            $commit.Accepted | Should -BeFalse
            $commit.Committed | Should -BeFalse
        }

        It 'H4 is written to the repository of a relative path in <Shell>' {
            @($results | Where-Object Case -EQ 'relative')[0].InPlace | Should -BeTrue
        }
    }

    Context 'the defaults under -File' {
        BeforeAll {
            $results = Invoke-Child 'defaults' @'
$null = [System.IO.Directory]::CreateDirectory("$here\scripts")
$names = @{ 'Initialize-DevEnvironment.ps1' = 'WorkingDirectory'; 'Build-Documentation.ps1' = 'SourcePath', 'OutputPath' }
foreach ($script in $names.Keys) {
    # The text before the first function: the param block and the lines that fill the defaults.
    $ast = Get-Ast $script
    $function = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })[0]
    $print = $names[$script] | ForEach-Object { "'$_=' + `$$_`r`n" }
    [System.IO.File]::WriteAllText("$here\scripts\$script", $ast.Extent.Text.Substring(0, $function.Extent.StartOffset) + "`r`n" + (-join $print), $utf8)
}
function Invoke-Script([string]$Case, [string]$Script, [string[]]$Arguments) {
    $lines = & $self -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$here\scripts\$Script" @Arguments 2>&1 | ForEach-Object { (Get-PlainText $_).Replace($here, '<here>') }
    @{ Case = $Case; Lines = @($lines) }
}
Invoke-Script 'setup, no argument' 'Initialize-DevEnvironment.ps1'
Invoke-Script 'setup, -WorkingDirectory' 'Initialize-DevEnvironment.ps1' '-WorkingDirectory', 'C:\given'
Invoke-Script 'docs, no argument' 'Build-Documentation.ps1'
Invoke-Script 'docs, -SourcePath' 'Build-Documentation.ps1' '-SourcePath', 'C:\given'
Invoke-Script 'docs, -OutputPath' 'Build-Documentation.ps1' '-OutputPath', 'C:\given'
# Called in this session, because 5.1 drops an empty argument when it starts a process.
@{ Case = 'setup, empty'; Lines = @(& "$here\scripts\Initialize-DevEnvironment.ps1" -WorkingDirectory '' | ForEach-Object { $_.Replace($here, '<here>') }) }
@{ Case = 'docs, empty'; Lines = @(& "$here\scripts\Build-Documentation.ps1" -SourcePath '' | ForEach-Object { $_.Replace($here, '<here>') }) }
'@
        }

        # An empty value is a given one, so the default does not replace it.
        It 'D1 are the right folders for <Case>, in <Shell>' -ForEach @(
            @{ Case = 'setup, no argument'; Expected = @('WorkingDirectory=<here>\scripts') }
            @{ Case = 'setup, -WorkingDirectory'; Expected = @('WorkingDirectory=C:\given') }
            @{ Case = 'setup, empty'; Expected = @('WorkingDirectory=') }
            @{ Case = 'docs, no argument'; Expected = @('SourcePath=<here>\scripts\..\src', 'OutputPath=<here>\scripts\..\build\docs') }
            @{ Case = 'docs, -SourcePath'; Expected = @('SourcePath=C:\given', 'OutputPath=<here>\scripts\..\build\docs') }
            @{ Case = 'docs, -OutputPath'; Expected = @('SourcePath=<here>\scripts\..\src', 'OutputPath=C:\given') }
            @{ Case = 'docs, empty'; Expected = @('SourcePath=', 'OutputPath=<here>\scripts\..\build\docs') }
        ) {
            @($results | Where-Object Case -EQ $Case)[0].Lines | Should -Be $Expected
        }
    }

    Context 'the profile change' {
        BeforeAll {
            $results = Invoke-Child 'profile' @'
. ([scriptblock]::Create((Get-FunctionText 'Set-ManagedProfileBlock')))
$accent = [string][char]0xE9
foreach ($root in "$here\checkout", "$here\caf$accent") {
    $null = [System.IO.Directory]::CreateDirectory("$root\src\PowerShell")
    [System.IO.File]::WriteAllText("$root\src\PowerShell\AzureArcFramework.psm1", "Write-Host 'imported'")
    New-ModuleManifest -Path "$root\src\PowerShell\AzureArcFramework.psd1" -RootModule 'AzureArcFramework.psm1'
}
$ansi = [System.Text.Encoding]::GetEncoding(0)
$encodings = @{
    'UTF-8'          = $utf8
    'UTF-8 with BOM' = New-Object System.Text.UTF8Encoding $true
    'ANSI'           = $ansi
    'UTF-16'         = [System.Text.Encoding]::Unicode
}
# The profile prints the code of its own letter.
$mine = "# caf$accent`r`nWrite-Host ('letter ' + [int][char]'$accent')"

function Set-Profile([string]$Case, [string]$Encoding, [string]$Checkout = 'checkout', [string]$Text = "$mine`r`n") {
    $file = "$here\$Case.ps1"
    if ($Encoding) { [System.IO.File]::WriteAllText($file, $Text, $encodings[$Encoding]) }
    foreach ($time in 1, 2) { Set-ManagedProfileBlock -ProfilePath $file -WorkingDirectory "$here\$Checkout" }
    $bytes = [System.IO.File]::ReadAllBytes($file)
    $text = $utf8.GetString($bytes, 3, $bytes.Length - 3)
    # In an administrator session the block loads no module, so it asks for a role that the user does not have.
    # Latin-1 keeps every byte.
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    [System.IO.File]::WriteAllBytes($file, $latin1.GetBytes($latin1.GetString($bytes).Replace('::Administrator)', '::Guest)')))
    $printed = & $self -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { Get-PlainText $_ }
    @{
        Case = $Case; Bom = [System.BitConverter]::ToString($bytes, 0, 3); Mine = $text.StartsWith("$mine`r`n", [System.StringComparison]::Ordinal)
        Blocks = [regex]::Matches($text, '# >>> Azure Arc Framework Development Profile >>>').Count; Printed = @($printed)
    }
}

@{ Case = 'premise'; Ansi = $ansi.GetString($ansi.GetBytes($accent)) -ceq $accent -and $ansi.GetBytes($accent).Length -eq 1 }
foreach ($encoding in $encodings.Keys) { Set-Profile $encoding $encoding }
Set-Profile 'UTF-8, checkout with an accent' 'UTF-8' "caf$accent"
Set-Profile 'does not exist' ''
Set-Profile 'is empty' 'UTF-8' -Text ''
[cultureinfo]::CurrentCulture = [cultureinfo]'he-IL'
Set-Profile 'ANSI, culture with another code page' 'ANSI'
[cultureinfo]::CurrentCulture = [cultureinfo]::InvariantCulture

$null = [System.IO.Directory]::CreateDirectory("$here\sub")
Set-Location -LiteralPath "$here\sub"
[System.IO.File]::WriteAllText("$here\sub\relative.ps1", "$mine`r`n", $utf8)
try { Set-ManagedProfileBlock -ProfilePath '.\relative.ps1' -WorkingDirectory "$here\checkout" } catch { $null = $_ }
@{ Case = 'relative'; Mine = [System.IO.File]::ReadAllText("$here\sub\relative.ps1").StartsWith("$mine`r`n`r`n# >>> Azure", [System.StringComparison]::Ordinal) }

# A program that holds the file like this lets Get-Content and Set-Content through, but not ReadAllBytes.
$open = "$here\open.ps1"
[System.IO.File]::WriteAllText($open, "$mine`r`n", $utf8)
$before = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($open))
$stream = New-Object System.IO.FileStream $open, 'Open', 'Write', 'ReadWrite'
$stopped = $false
try { Set-ManagedProfileBlock -ProfilePath $open -WorkingDirectory "$here\checkout" 2>$null } catch { $stopped = $true } finally { $stream.Dispose() }
@{ Case = 'open'; Stopped = $stopped; Same = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($open)) -ceq $before }
'@
        }

        It 'P1 keeps the text of a profile in <Case>, and adds one block, in <Shell>' -ForEach @(
            @{ Case = 'UTF-8' }
            @{ Case = 'UTF-8 with BOM' }
            @{ Case = 'ANSI' }
            @{ Case = 'UTF-16' }
            @{ Case = 'UTF-8, checkout with an accent' }
            @{ Case = 'ANSI, culture with another code page' }
        ) {
            @($results | Where-Object Case -EQ 'premise')[0].Ansi | Should -BeTrue -Because 'the ANSI rows need a code page that holds the letter in one byte'
            $file = @($results | Where-Object Case -EQ $Case)[0]
            $file.Bom | Should -Be 'EF-BB-BF'
            $file.Mine | Should -BeTrue
            $file.Blocks | Should -Be 1
            $file.Printed | Should -Be @('letter 233', 'imported')
        }

        It 'P2 adds one block when the profile <Case>, in <Shell>' -ForEach @(
            @{ Case = 'does not exist' }
            @{ Case = 'is empty' }
        ) {
            $file = @($results | Where-Object Case -EQ $Case)[0]
            $file.Bom | Should -Be 'EF-BB-BF'
            $file.Blocks | Should -Be 1
            $file.Printed | Should -Be @('imported')
        }

        It 'P3 reads the profile of a relative path in <Shell>' {
            @($results | Where-Object Case -EQ 'relative')[0].Mine | Should -BeTrue
        }

        It 'P4 leaves a profile alone whose bytes it cannot read, in <Shell>' {
            $file = @($results | Where-Object Case -EQ 'open')[0]
            $file.Stopped | Should -BeTrue
            $file.Same | Should -BeTrue
        }
    }
}
