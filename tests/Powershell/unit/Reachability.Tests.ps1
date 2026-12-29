# tests/Powershell/unit/Reachability.Tests.ps1
#
# Fails when no exported command can reach a function of the imported module.
#
# The functions and the exports come from the imported module, so when two files define a name, the
# test follows the definition that the module uses. From each export it follows, in the parsed code:
#   - a command with the function's name;
#   - a string that is exactly the function's name (for example Get-Command -Name 'X');
#   - a string that ends in the file name of a script under src/Powershell. The functions of that
#     script can then be reached by name, which covers the stage files of the remediation workflow.
# A function nested in the caller hides a module function of the same name.
#
# Limits. The test reports a function that is in use when its only use is one of these:
#   - a call in the top-level code of a script or of AzureArcFramework.psm1, which the import runs;
#   - a name that is put together at run time, or that a caller passes in (the handlers of
#     Invoke-ErrorHandler);
#   - ${function:X}, or a script path in a string that holds a variable ("$PSScriptRoot\X.ps1").
# It can also miss unused code:
#   - a definition that the import replaces or never makes, such as the fallback functions in
#     AzureArcFramework.psm1, isn't a function of the module;
#   - a call in a nested function counts, even if nothing calls the nested function;
#   - a call that a stage script makes to its own function also counts for the module's function of
#     that name.

BeforeAll {
    . ([System.IO.Path]::Combine($PSScriptRoot, '..\_support\Import-FrameworkModule.ps1'))
    $script:SourceRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..\..\..\src\Powershell'))

    # The functions a script defines, without those nested in another function.
    function Get-ScriptFunction {
        param([string]$Path)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        foreach ($definition in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
            $parent = $definition.Parent
            while ($parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            if ($parent) { continue }
            [pscustomobject]@{ Name = $definition.Name; Id = '{0}:{1}' -f $Path, $definition.Extent.StartOffset; Ast = $definition }
        }
    }

    # The commands and the whole strings in a function, without the names of its nested functions.
    function Get-UsedName {
        param([System.Management.Automation.Language.FunctionDefinitionAst]$Definition)
        $nested = @($Definition.Body.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        foreach ($node in $Definition.FindAll({ $true }, $true)) {
            $name = if ($node -is [System.Management.Automation.Language.CommandAst]) { $node.GetCommandName() -replace '^.*\\', '' }
            elseif ($node -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                # The name of a command is a string too, and the line above has read it.
                $isCommandName = $node.Parent -is [System.Management.Automation.Language.CommandAst] -and $node.Parent.CommandElements[0] -eq $node
                if (-not $isCommandName) { $node.Value }
            }
            if ($name -and $name -notin $nested) { $name }
        }
    }

    # The Id of each function that the functions named in -Start can reach. -ScriptPath maps the
    # file name of a script to its paths.
    function Get-ReachableId {
        param([object[]]$Function, [string[]]$Start, [hashtable]$ScriptPath)
        $byName = @{}
        foreach ($item in $Function) { $byName[$item.Name] = $item }
        $seenName = @{}
        $seenId = @{}
        $queue = [System.Collections.Generic.Queue[object]]::new()
        foreach ($name in $Start) { $queue.Enqueue($byName[$name]) }
        while ($queue.Count) {
            $current = $queue.Dequeue()
            if ($seenId.ContainsKey($current.Id)) { continue }
            $seenId[$current.Id] = $true
            foreach ($name in Get-UsedName -Definition $current.Ast) {
                if ($seenName.ContainsKey($name)) { continue }
                $seenName[$name] = $true
                foreach ($path in $ScriptPath[($name -split '[\\/]')[-1]]) {
                    foreach ($item in Get-ScriptFunction -Path $path) {
                        if ($byName.ContainsKey($item.Name)) { continue }
                        $byName[$item.Name] = $item
                        # The name can come before the script that defines it.
                        if ($seenName.ContainsKey($item.Name)) { $queue.Enqueue($item) }
                    }
                }
                if ($byName.ContainsKey($name)) { $queue.Enqueue($byName[$name]) }
            }
        }
        $seenId.Keys
    }

    $case = Invoke-InFramework -WorkingDirectory ([System.IO.Path]::Combine($TestDrive, 'import')) -TimeoutSeconds 120 -ScriptText @'
$module = Get-Module -Name AzureArcFramework
[pscustomobject]@{
    Exports = @($module.ExportedFunctions.Keys)
    Functions = @(& $module { Get-ChildItem -Path Function: } | Where-Object { $_.ScriptBlock.File } |
        ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.ScriptBlock.File, $_.ScriptBlock.Ast.Extent.StartOffset })
}
'@
    if ($case.Outcome -ne 'Returned') { throw "The import failed: $($case.Outcome) $($case.Message)" }
    $answer = $case.Output | ConvertFrom-Json
    $script:Exports = @($answer.Exports)

    $script:ScriptPath = @{}
    foreach ($path in [System.IO.Directory]::GetFiles($script:SourceRoot, '*.ps1', 'AllDirectories')) {
        $script:ScriptPath[[System.IO.Path]::GetFileName($path)] += @($path)
    }

    # Each function of the module with its parsed definition. Write-Log is set from the body of
    # Write-FrameworkLog, so both names have the same Id.
    $definitions = @{}
    $script:ModuleFunctions = @(foreach ($line in $answer.Functions) {
            $name, $path, $offset = $line -split '\|'
            if (-not $path.StartsWith($script:SourceRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            if (-not $definitions.ContainsKey($path)) { $definitions[$path] = @(Get-ScriptFunction -Path $path) }
            $id = "${path}:$offset"
            [pscustomobject]@{ Name = $name; Id = $id; Ast = ($definitions[$path] | Where-Object { $_.Id -eq $id }).Ast }
        })
}

Describe 'Functions of the module' {
    It 'reads the functions and the exports of the module' {
        $script:Exports | Should -Contain 'Start-AIRemediationWorkflow'
        $script:ModuleFunctions.Name | Should -Contain 'Get-RemoteServiceStatus'
        @($script:ModuleFunctions | Where-Object { -not $_.Ast }) | Should -HaveCount 0
    }

    It 'an exported command can reach each function' {
        $reached = @(Get-ReachableId -Function $script:ModuleFunctions -Start $script:Exports -ScriptPath $script:ScriptPath)
        $unreached = @($script:ModuleFunctions | Where-Object { $_.Id -notin $reached } | ForEach-Object { '{0} in {1}' -f $_.Name, ($_.Id -replace '^.*[\\/]|:\d+$', '') } | Sort-Object)
        $unreached | Should -HaveCount 0 -Because "each function must be used by an exported command or deleted: $($unreached -join ', ')"
    }

    It 'follows commands, strings and script paths' {
        $module = [System.IO.Path]::Combine($TestDrive, 'Module.ps1')
        $stage = [System.IO.Path]::Combine($TestDrive, 'Stage.ps1')
        [System.IO.File]::WriteAllText($module, @'
function Start-Export {
    function Get-Hidden { }
    Get-Hidden
    Get-ByCommand
    & (Get-Command -Name 'Get-ByString')
    Get-FromStage
    . (Join-Path $PSScriptRoot '..\stages\Stage.ps1')
    Get-FromStageLater
    Get-InBoth
}
function Get-ByCommand { Module\Get-ByQualifiedName }
function Get-ByQualifiedName { }
function Get-ByString { }
function Get-ByStage { }
function Get-InBoth { }
function Get-Hidden { }
function Get-UnusedOne { Get-UnusedTwo }
function Get-UnusedTwo { Get-UnusedOne }
Get-UnusedOne
'@)
        [System.IO.File]::WriteAllText($stage, @'
function Get-FromStage { function Get-Nested { } ; Get-ByStage }
function Get-FromStageLater { }
function Get-InBoth { }
function Get-NotCalled { Get-Hidden }
'@)
        $functions = @(Get-ScriptFunction -Path $module)
        $reached = @(Get-ReachableId -Function $functions -Start 'Start-Export' -ScriptPath @{ 'Stage.ps1' = @($stage) })
        $all = $functions + @(Get-ScriptFunction -Path $stage)
        @($all | Where-Object { $_.Id -in $reached } | ForEach-Object { '{0} {1}' -f ($_.Id -replace '^.*[\\/]|\.ps1:\d+$', ''), $_.Name }) | Should -Be @(
            'Module Start-Export'
            'Module Get-ByCommand'
            'Module Get-ByQualifiedName'
            'Module Get-ByString'
            'Module Get-ByStage'
            'Module Get-InBoth'
            'Stage Get-FromStage'
            'Stage Get-FromStageLater'
        )
        @(Get-ScriptFunction -Path $stage).Name | Should -Be @('Get-FromStage', 'Get-FromStageLater', 'Get-InBoth', 'Get-NotCalled')
    }
}
