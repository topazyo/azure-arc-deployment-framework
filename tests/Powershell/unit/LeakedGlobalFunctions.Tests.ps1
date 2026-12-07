# Tests for tests/Powershell/_support/LeakedGlobalFunctions.ps1 (PR-113). Each row seeds global
# functions with Test-PR113* names, and AfterEach removes them through this file's own view rather
# than the helper, and throws if a name is still there after three attempts.
BeforeAll {
    . (Join-Path $PSScriptRoot '..\_support\LeakedGlobalFunctions.ps1')

    # Code in an unimported module resolves functions through the module and global scopes only,
    # so this sees the global function table and not this file's own scopes.
    $script:GlobalView = Microsoft.PowerShell.Core\New-Module -ScriptBlock { } -Function @()

    function script:Get-GlobalFunction {
        param([string]$FunctionName)
        & $script:GlobalView {
            param($n)
            Microsoft.PowerShell.Management\Get-Item -LiteralPath "Function:\$n" -ErrorAction SilentlyContinue
        } $FunctionName
    }

    function script:Set-GlobalFunction {
        param([string]$FunctionName, [scriptblock]$Body, [System.Management.Automation.ScopedItemOptions]$Options = 'None')
        Microsoft.PowerShell.Management\Set-Item -LiteralPath "Function:global:$FunctionName" -Value $Body -Options $Options
    }

    $script:SeededNames = @('Test-PR113Leak', 'Test-PR113Shadowed', 'Test-PR113Restored', 'Test-PR113Wild[1]',
        'Test-PR113Wild1', 'Test-PR113Over', 'Test-PR113First', 'Test-PR113ReadOnly')
    $script:ProbeModules = @('PR113ExportProbe', 'PR113OverProbe')
}

Describe 'LeakedGlobalFunctions.ps1' {
    AfterEach {
        foreach ($seeded in $script:SeededNames) {
            $attempts = 0
            while (& $script:GlobalView { param($n) Microsoft.PowerShell.Management\Test-Path -LiteralPath "Function:\$n" } $seeded) {
                if ($attempts -ge 3) { throw "Could not remove the seeded global function $seeded." }
                & $script:GlobalView {
                    param($n)
                    Microsoft.PowerShell.Management\Remove-Item -LiteralPath "Function:\$n" -Force -ErrorAction SilentlyContinue
                } $seeded
                $attempts++
            }
        }
        foreach ($moduleName in $script:ProbeModules) {
            Microsoft.PowerShell.Core\Remove-Module -Name $moduleName -ErrorAction SilentlyContinue
        }
    }

    It 'removes a module-less global function and saves its definition' {
        Set-GlobalFunction 'Test-PR113Leak' { 'leaked' }
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Leak' -SavedTo $saved

        Get-GlobalFunction 'Test-PR113Leak' | Should -BeNullOrEmpty
        @($saved.Keys) | Should -Be @('Test-PR113Leak')
        & $saved['Test-PR113Leak'] | Should -Be 'leaked'
    }

    It 'takes the global function and leaves a function of the same name in the caller''s scope' {
        Set-GlobalFunction 'Test-PR113Shadowed' { 'global' }
        function Test-PR113Shadowed { 'local' }
        function Test-PR113LocalOnly { 'local-only' }
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Shadowed', 'Test-PR113LocalOnly' -SavedTo $saved

        @($saved.Keys) | Should -Be @('Test-PR113Shadowed')
        & $saved['Test-PR113Shadowed'] | Should -Be 'global'
        Get-GlobalFunction 'Test-PR113Shadowed' | Should -BeNullOrEmpty
        Test-PR113Shadowed | Should -Be 'local'
        Test-PR113LocalOnly | Should -Be 'local-only'
    }

    It 'leaves a function exported by an imported module in place' {
        $module = Microsoft.PowerShell.Core\New-Module -Name PR113ExportProbe -ScriptBlock {
            function Test-PR113Exported { 'exported' }
            Export-ModuleMember -Function Test-PR113Exported
        }
        Microsoft.PowerShell.Core\Import-Module $module -Global
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Exported' -SavedTo $saved

        $saved.Count | Should -Be 0
        (Get-GlobalFunction 'Test-PR113Exported').Module.Name | Should -Be 'PR113ExportProbe'
        Test-PR113Exported | Should -Be 'exported'
    }

    It 'removes a leaked global that overwrote a function imported from a module' {
        # The leakers' shape: Set-Item Function:global:X over a module's imported X (for example
        # NetTCPIP's Test-NetConnection) rewrites that entry, which then belongs to no module.
        $module = Microsoft.PowerShell.Core\New-Module -Name PR113OverProbe -ScriptBlock {
            function Test-PR113Over { 'exported' }
            Export-ModuleMember -Function Test-PR113Over
        }
        Microsoft.PowerShell.Core\Import-Module $module -Global
        Set-GlobalFunction 'Test-PR113Over' { 'leaked' }
        (Get-GlobalFunction 'Test-PR113Over').Module | Should -BeNullOrEmpty
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Over' -SavedTo $saved

        @($saved.Keys) | Should -Be @('Test-PR113Over')
        & $saved['Test-PR113Over'] | Should -Be 'leaked'
        Get-GlobalFunction 'Test-PR113Over' | Should -BeNullOrEmpty
    }

    It 'skips a name that has no function' {
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Absent' -SavedTo $saved

        $saved.Count | Should -Be 0
    }

    It 'stops at a leaked function it cannot remove and keeps what it already saved' {
        Set-GlobalFunction 'Test-PR113First' { 'first' }
        Set-GlobalFunction 'Test-PR113ReadOnly' { 'read-only' } -Options ReadOnly
        $saved = @{}

        $err = { Remove-LeakedGlobalFunction -Name 'Test-PR113First', 'Test-PR113ReadOnly' -SavedTo $saved } |
            Should -Throw -PassThru

        $err.FullyQualifiedErrorId | Should -BeLike 'FunctionNotRemovable,*'
        $saved.Keys | Should -Contain 'Test-PR113First'
        & $saved['Test-PR113First'] | Should -Be 'first'
        Get-GlobalFunction 'Test-PR113First' | Should -BeNullOrEmpty
        # Still in place, so not saved: restoring over it would throw in AfterAll.
        $saved.Keys | Should -Not -Contain 'Test-PR113ReadOnly'
    }

    It 'puts each saved definition back in the global table' {
        Set-GlobalFunction 'Test-PR113Restored' { 'original' }
        Set-GlobalFunction 'Test-PR113Leak' { 'second' }
        $saved = @{}
        Remove-LeakedGlobalFunction -Name 'Test-PR113Restored', 'Test-PR113Leak' -SavedTo $saved
        Get-GlobalFunction 'Test-PR113Restored' | Should -BeNullOrEmpty
        Get-GlobalFunction 'Test-PR113Leak' | Should -BeNullOrEmpty

        Restore-LeakedGlobalFunction -Saved $saved

        $restored = Get-GlobalFunction 'Test-PR113Restored'
        $restored | Should -Not -BeNullOrEmpty
        $restored.Module | Should -BeNullOrEmpty
        & $restored.ScriptBlock | Should -Be 'original'
        & (Get-GlobalFunction 'Test-PR113Leak').ScriptBlock | Should -Be 'second'
    }

    It 'treats wildcard characters in a name literally' {
        Set-GlobalFunction 'Test-PR113Wild[1]' { 'bracket' }
        Set-GlobalFunction 'Test-PR113Wild1' { 'plain' }
        $saved = @{}

        Remove-LeakedGlobalFunction -Name 'Test-PR113Wild[1]' -SavedTo $saved

        @($saved.Keys) | Should -Be @('Test-PR113Wild[1]')
        & $saved['Test-PR113Wild[1]'] | Should -Be 'bracket'
        Get-GlobalFunction 'Test-PR113Wild[1]' | Should -BeNullOrEmpty
        & (Get-GlobalFunction 'Test-PR113Wild1').ScriptBlock | Should -Be 'plain'

        Restore-LeakedGlobalFunction -Saved $saved

        & (Get-GlobalFunction 'Test-PR113Wild[1]').ScriptBlock | Should -Be 'bracket'
        & (Get-GlobalFunction 'Test-PR113Wild1').ScriptBlock | Should -Be 'plain'
    }
}
