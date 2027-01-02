# Initialize-GitHooks and the pre-commit.ps1 it writes (scripts/Initialize-DevEnvironment.ps1). The function is loaded
# from the script's AST: running the script would write the hooks folder of this checkout and the PowerShell profile.

Describe 'Initialize-GitHooks' {
    BeforeAll {
        $scriptPath = Join-Path $PSScriptRoot '../../../scripts/Initialize-DevEnvironment.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path -LiteralPath $scriptPath).ProviderPath, [ref]$null, [ref]$null)
        $function = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-GitHooks'
            }, $false)
        . ([scriptblock]::Create($function.Extent.Text))

        # Git sets some of these for a hook. They are cleared, so that the calls below use the test repositories.
        $savedEnvironment = @{}
        foreach ($variable in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_CONFIG_GLOBAL', 'GIT_CEILING_DIRECTORIES', 'VIRTUAL_ENV') {
            $savedEnvironment[$variable] = [Environment]::GetEnvironmentVariable($variable)
            Set-Item -Path "env:$variable" -Value $null
        }
        $env:GIT_CEILING_DIRECTORIES = $TestDrive
        $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'gitconfig'
        Set-Content -Path $env:GIT_CONFIG_GLOBAL -Value "[user]`nname = test`nemail = test@example.invalid"

        # A main checkout without a hooks folder, and a linked worktree of it.
        function New-TestRepository([string]$Name) {
            $main = Join-Path $TestDrive "$Name/main"
            $linked = Join-Path $TestDrive "$Name/linked"
            git init -q --template= $main
            git -C $main commit -q --allow-empty -m base
            git -C $main worktree add -q $linked
            if ($LASTEXITCODE -ne 0) { throw 'the test repository was not created' }
            [pscustomobject]@{ Main = $main; Linked = $linked; Hooks = Join-Path $main '.git/hooks' }
        }

        # With the default preference, as when a developer runs the script.
        function Install-Hook([string]$Path) {
            $ErrorActionPreference = 'Continue'
            Initialize-GitHooks -WorkingDirectory $Path 2>$null
        }
    }

    AfterAll {
        foreach ($variable in $savedEnvironment.Keys) {
            Set-Item -Path "env:$variable" -Value $savedEnvironment[$variable]
        }
    }

    It 'writes both hook files to the hooks folder of the main checkout when called from <Case>' -ForEach @(
        @{ Case = 'the main checkout'; From = 'Main'; Repository = 'from-main' }
        @{ Case = 'a linked worktree'; From = 'Linked'; Repository = 'from-linked' }
        @{ Case = 'a linked worktree of a checkout whose path is not ASCII'; From = 'Linked'; Repository = "from-$([char]0xE9)" }
    ) {
        $repo = New-TestRepository $Repository
        $encoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(28591)
            Install-Hook $repo.$From
            $encodingAfter = [Console]::OutputEncoding.WebName
        }
        finally {
            [Console]::OutputEncoding = $encoding
        }
        (Get-ChildItem -LiteralPath $repo.Hooks -ErrorAction Ignore).Name | Sort-Object | Should -Be @('pre-commit', 'pre-commit.ps1')
        $encodingAfter | Should -Be 'iso-8859-1'
    }

    It 'stops and writes no hook when core.hooksPath is <Case>' -ForEach @(
        @{ Case = 'set'; Value = 'custom'; Repository = 'hookspath-set' }
        @{ Case = 'empty'; Value = ''; Repository = 'hookspath-empty' }
    ) {
        $repo = New-TestRepository $Repository
        Add-Content -Path (Join-Path $repo.Main '.git/config') -Value "[core]`nhooksPath = $Value"
        { Install-Hook $repo.Main } | Should -Throw -ExpectedMessage '*core.hooksPath*'
        Get-ChildItem -LiteralPath $repo.Main -Recurse -Force -Filter 'pre-commit*' | Should -BeNullOrEmpty
    }

    It 'stops and writes no hook when <Exported> names another repository' -ForEach @(
        @{ Exported = 'GIT_DIR' }
        @{ Exported = 'GIT_COMMON_DIR' }
    ) {
        $repo = New-TestRepository $Exported
        $other = New-TestRepository "$Exported-other"
        Set-Item -Path "env:$Exported" -Value (Join-Path $other.Main '.git')
        try {
            { Install-Hook $repo.Main } | Should -Throw -ExpectedMessage '*GIT_COMMON_DIR is set*'
        }
        finally {
            Set-Item -Path "env:$Exported" -Value $null
        }
        Get-ChildItem -LiteralPath $repo.Main, $other.Main -Recurse -Force -Filter 'pre-commit*' | Should -BeNullOrEmpty
    }

    It 'stops and writes no hook in a folder inside another repository' {
        $repo = New-TestRepository 'inside'
        $folder = New-Item -ItemType Directory -Path (Join-Path $repo.Main 'framework')
        { Install-Hook $folder.FullName } | Should -Throw -ExpectedMessage '*not the root of its Git repository*'
        Get-ChildItem -LiteralPath $repo.Main -Recurse -Force -Filter 'pre-commit*' | Should -BeNullOrEmpty
    }

    It 'stops and writes no hook outside a Git repository' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'no-repository')
        { Install-Hook $folder.FullName } | Should -Throw -ExpectedMessage '*git rev-parse failed*'
        Get-ChildItem -LiteralPath $folder.FullName -Force | Should -BeNullOrEmpty
    }

    It 'stops when the hooks folder is a file' {
        $repo = New-TestRepository 'hooks-file'
        New-Item -ItemType File -Path $repo.Hooks
        { Install-Hook $repo.Main } | Should -Throw -ExpectedMessage '*\hooks\pre-commit.ps1*'
    }

    # A mock, because Set-Content on a folder or a read-only file throws without -ErrorAction Stop.
    It 'stops when the write of pre-commit.ps1 fails' {
        $repo = New-TestRepository 'failed-pre-commit.ps1'
        Mock Set-Content {
            $action = if ($PesterBoundParameters.ContainsKey('ErrorAction')) { $PesterBoundParameters['ErrorAction'] } else { 'Continue' }
            Write-Error 'the write failed' -ErrorAction $action
        } -ParameterFilter { $Path -like '*pre-commit.ps1' }
        { Install-Hook $repo.Main } | Should -Throw -ExpectedMessage 'the write failed'
        Should -Invoke Set-Content -Times 1 -Exactly -ParameterFilter { $Path -like '*pre-commit.ps1' }
    }

    It 'stops when the write of pre-commit fails' {
        $repo = New-TestRepository 'failed-pre-commit'
        New-Item -ItemType Directory -Path (Join-Path $repo.Hooks 'pre-commit')
        { Install-Hook $repo.Main } | Should -Throw -ExpectedMessage '*\hooks\pre-commit''*'
    }

    # The venv python is a copy of where.exe, which rejects the hook's arguments, so each run ends at the first tool.
    It 'the hook uses the python of <Case>' -ForEach @(
        @{ Case = 'the venv of the worktree'; Venvs = 'Linked', 'Main'; Expected = 'Linked'; Active = $null; Repository = 'python-linked' }
        @{ Case = 'the venv of the main checkout when the worktree has none'; Venvs = @('Main'); Expected = 'Main'; Active = $null; Repository = 'python-main' }
        @{ Case = 'PATH when there is no venv'; Venvs = @(); Expected = 'PATH'; Active = $null; Repository = 'python-path' }
        @{ Case = 'PATH when a virtual environment is active'; Venvs = 'Linked', 'Main'; Expected = 'PATH'; Active = 'active'; Repository = 'python-active' }
    ) {
        $repo = New-TestRepository $Repository
        Install-Hook $repo.Linked
        foreach ($tree in $Venvs) {
            $scripts = New-Item -ItemType Directory -Path (Join-Path $repo.$tree 'venv/Scripts')
            Copy-Item -Path "$env:SystemRoot/System32/where.exe" -Destination (Join-Path $scripts.FullName 'python.exe')
        }
        $want = if ($Expected -eq 'PATH') { (Get-Command python).Source } else { (Resolve-Path (Join-Path $repo.$Expected 'venv/Scripts/python.exe')).Path }
        $env:VIRTUAL_ENV = $Active
        try {
            $output = pwsh -NoProfile -NonInteractive -File (Join-Path $repo.Hooks 'pre-commit.ps1') -RepositoryRoot $repo.Linked 2>&1
        }
        finally {
            $env:VIRTUAL_ENV = $null
        }
        # Only this line: escape characters in the tools' output would break Pester's result file when the row fails.
        @($output | ForEach-Object { "$_" }) -match '^Using Python: ' | Should -Be "Using Python: $want"
    }
}
