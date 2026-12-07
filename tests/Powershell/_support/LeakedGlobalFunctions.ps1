# tests/Powershell/_support/LeakedGlobalFunctions.ps1
#
# Takes the global functions that earlier test files left behind (Set-Item Function:global:X with
# no cleanup) out of the way for one test file, and puts them back afterwards.
#
# The psm1 defines its not-implemented stubs (Get-ArcAgentStatus, Test-ArcConnection, ...) only when
# Get-Command finds no command of that name at import. That Get-Command runs in the module's session
# state, which sees the module's own scope and the global scope, so a leftover global of such a name
# takes the stub's place on re-import. A leftover named like an external command (Get-WmiObject,
# Test-NetConnection) replaces that command for the module's callers; in Prerequisites.Module.Tests.ps1
# a leftover Test-NetConnection was measured to break rows that mock it in the module's scope.
#
# Usage, in the test file's BeforeAll, before Import-Module:
#     . (Join-Path $PSScriptRoot '..\_support\LeakedGlobalFunctions.ps1')
#     $script:SavedGlobals = @{}
#     Remove-LeakedGlobalFunction -Name 'X', 'Y' -SavedTo $script:SavedGlobals
# and early in AfterAll, before anything that can throw:
#     Restore-LeakedGlobalFunction -Saved $script:SavedGlobals
# The caller creates the hashtable and each definition is saved as soon as it is removed, so a
# failure part-way through still leaves every removed definition with the caller for AfterAll.
#
# Every lookup, removal and restore runs inside an unimported dynamic module (the view). Its scope
# chain is the view's own scope, then the global scope: the same functions the psm1's import-time
# Get-Command sees. Functions in the test file's own scopes are therefore neither saved nor removed,
# which a lookup through $ExecutionContext.SessionState would do, because that resolves from the
# caller's current scope. A function that belongs to a module (an export imported into the global
# scope) is left alone; a leftover written over such an export belongs to no module and is removed.
# Remove-Item 'Function:global:X' leaves the function in place, so the view removes the unqualified
# path, whose nearest definition there is the global one. Cmdlets are module-qualified because the
# leftovers include stubs of core cmdlets.

function Remove-LeakedGlobalFunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Name,
        [Parameter(Mandatory)][hashtable]$SavedTo
    )
    $view = Microsoft.PowerShell.Core\New-Module -ScriptBlock { } -Function @()
    foreach ($functionName in $Name) {
        $function = & $view {
            param($n)
            Microsoft.PowerShell.Management\Get-Item -LiteralPath "Function:\$n" -ErrorAction SilentlyContinue
        } $functionName
        if ($null -eq $function -or $null -ne $function.Module) { continue }
        & $view {
            param($n)
            Microsoft.PowerShell.Management\Remove-Item -LiteralPath "Function:\$n" -ErrorAction Stop
        } $functionName
        # Saved only once removed: a function that could not be removed is still in place, and
        # restoring over it (a ReadOnly one, say) would throw in AfterAll.
        $SavedTo[$functionName] = $function.ScriptBlock
    }
}

function Restore-LeakedGlobalFunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Saved
    )
    $view = Microsoft.PowerShell.Core\New-Module -ScriptBlock { } -Function @()
    foreach ($functionName in @($Saved.Keys)) {
        & $view {
            param($n, $block)
            Microsoft.PowerShell.Management\Set-Item -LiteralPath "Function:global:$n" -Value $block -ErrorAction Stop
        } $functionName $Saved[$functionName]
    }
}
