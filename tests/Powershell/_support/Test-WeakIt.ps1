# tests/Powershell/_support/Test-WeakIt.ps1
#
# Weak-It ratchet (AR-81). Parse-only: it reads *.Tests.ps1 files with the
# PowerShell parser and never runs them, so it is safe to run anywhere.
#
# A Pester It is "weak" when it has no assertion at all, or when every assertion
# it makes is one of these, which pass for almost any output:
#   Should -Not -BeNullOrEmpty    Should -Not -BeNull    Should -Not -Throw
#   Should -BeOfType (-HaveType)  Should -BeGreaterOrEqual 0 (-GE 0)
# Any other Should operator (including Should -Invoke), Assert-MockCalled and
# Assert-VerifiableMock count as real assertions. A `throw` inside an It is not
# counted: in this suite it appears only in Mock bodies.
#
# Assertions in a function that the It calls by name count too, also through
# other functions, when the file holds exactly one function statement for that
# name. A scope prefix (script:, global:, local:, private:) is ignored in both
# places. A function from another file, or a name with more than one function
# statement, is not followed, so its assertions do not count.
# Known limits. In each of these an It that proves nothing can count as strong:
#   - It is not known whether a call is reached, whether a function nested in a
#     helper is called at all, or whether the definition is visible where the It
#     calls it. A helper called in a Mock body or in a branch counts, as a Should
#     written in that place does.
#   - A definition made through the Function: drive (Set-Item Function:X) and a
#     Mock of the helper are not seen: the function statement is followed although
#     another body may run.
#   - A helper whose real assertion is only about its own setup counts.
#   - A weak value passed to a helper as an argument is not seen
#     (Assert-AtLeast 0, where the helper uses Should -BeGreaterOrEqual $Minimum).
#
# Check mode (default) fails (exit 1) when:
#   - an It is weak and the baseline does not list it (a new weak It), or a key
#     occurs more often than the baseline allows;
#   - the baseline lists a weak It that is gone or no longer weak (stale: lower
#     the baseline with -Update in the same PR, so a fixed It cannot regress);
#   - with -BaseBaselinePath, an entry is new or higher than in the base
#     branch's baseline (so -Update cannot be used to admit a new weak It);
#   - a test file fails to parse, no test files are found, or a baseline is
#     missing or not valid.
# -Update rewrites the baseline from the current tree; review its diff.
# -PassThru emits one object per weak It and skips the baseline entirely.
#
# Baseline keys are the test file path relative to -TestRoot (forward slashes)
# and the Describe/Context/It names joined with ' > ', compared without regard
# to case. An It with -ForEach or -TestCases is one key. A weak It cannot be
# renamed or moved: the new key would be new to the base baseline. Give it a
# real assertion instead.

[CmdletBinding()]
param(
    # Defaults are set below: Windows PowerShell 5.1 leaves $PSScriptRoot empty
    # inside param-block defaults.
    [string]$TestRoot,

    [string]$BaselinePath,

    # The base branch's baseline (CI passes it on pull requests). When given,
    # no entry may exceed its count there.
    [string]$BaseBaselinePath,

    [switch]$Update,

    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $TestRoot) { $TestRoot = Join-Path $PSScriptRoot '..' }
if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot 'weak-it-baseline.json' }

function Get-BlockName {
    # First positional argument (or -Name) of Describe/Context/It, unexpanded.
    param($CommandAst)
    $elements = $CommandAst.CommandElements
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $el = $elements[$i]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
            if ($el.ParameterName -eq 'Name') {
                if ($el.Argument) { return Get-LiteralText $el.Argument }
                if ($i + 1 -lt $elements.Count) { return Get-LiteralText $elements[$i + 1] }
            }
            # Skip the value of Pester's value-taking parameters; -Skip, -Pending
            # and -Focus are switches and must not swallow the name after them.
            if (-not $el.Argument -and $el.ParameterName -in 'Tag', 'ForEach', 'TestCases', 'Fixture', 'Test') {
                $i++
            }
            continue
        }
        if ($el -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { continue }
        return Get-LiteralText $el
    }
    return '<unnamed>'
}

function Get-LiteralText {
    param($Ast)
    if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $Ast -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        return $Ast.Value
    }
    return $Ast.Extent.Text
}

function Get-ParameterArgument {
    # Value given to -Name on a command: -Name:value or -Name value.
    param($CommandAst, [string]$Name)
    $elements = $CommandAst.CommandElements
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $el = $elements[$i]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and $el.ParameterName -eq $Name) {
            if ($el.Argument) { return $el.Argument }
            if ($i + 1 -lt $elements.Count -and
                $elements[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                return $elements[$i + 1]
            }
        }
    }
    return $null
}

function Test-IsZeroLiteral {
    param($Ast)
    # Unwrap (0) and ((0)).
    while ($Ast -is [System.Management.Automation.Language.ParenExpressionAst] -and
        $Ast.Pipeline -is [System.Management.Automation.Language.PipelineAst] -and
        $Ast.Pipeline.PipelineElements.Count -eq 1 -and
        $Ast.Pipeline.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
        $Ast = $Ast.Pipeline.PipelineElements[0].Expression
    }
    return ($Ast -is [System.Management.Automation.Language.ConstantExpressionAst] -and
        $Ast.Value -is [ValueType] -and $Ast.Value -eq 0)
}

function Test-IsWeakShould {
    # Operator aliases from Pester 5.7.1: HaveType = BeOfType, GE = BeGreaterOrEqual.
    param($ShouldAst)
    $names = @($ShouldAst.CommandElements |
        Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
        ForEach-Object { $_.ParameterName.ToLowerInvariant() })
    $not = $names -contains 'not'
    if ($names -contains 'beoftype' -or $names -contains 'havetype') { return $true }
    if ($not -and ($names -contains 'benullorempty' -or $names -contains 'benull' -or $names -contains 'throw')) {
        return $true
    }
    if (-not $not -and ($names -contains 'begreaterorequal' -or $names -contains 'ge')) {
        $arg = Get-ParameterArgument $ShouldAst 'BeGreaterOrEqual'
        if (-not $arg) { $arg = Get-ParameterArgument $ShouldAst 'GE' }
        if (-not $arg) { $arg = Get-ParameterArgument $ShouldAst 'ExpectedValue' }
        if (Test-IsZeroLiteral $arg) { return $true }
    }
    return $false
}

$scopePrefix = '^(script|global|local|private):'

function Get-FunctionTable {
    # Function name without its scope prefix -> its definitions in the file. A class
    # method is a FunctionDefinitionAst too, but no command can call it.
    param($FileAst)
    $table = @{}
    $definitions = $FileAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Parent -isnot [System.Management.Automation.Language.FunctionMemberAst]
        }, $true)
    foreach ($definition in $definitions) {
        $name = $definition.Name -replace $scopePrefix, ''
        if (-not $table.ContainsKey($name)) { $table[$name] = @() }
        $table[$name] += $definition
    }
    return $table
}

function Get-ReachedCommand {
    # The commands in $Ast and in the functions it calls, each function once. A name
    # with more than one definition is not followed: which one runs is not known.
    param($Ast, [hashtable]$Functions)
    $isCommand = { param($n) $n -is [System.Management.Automation.Language.CommandAst] }
    $seen = @{}
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue($Ast)
    while ($queue.Count -gt 0) {
        foreach ($command in $queue.Dequeue().FindAll($isCommand, $true)) {
            $command
            $name = $command.GetCommandName() -replace $scopePrefix, ''
            if (-not $Functions.ContainsKey($name) -or $seen.ContainsKey($name)) { continue }
            $seen[$name] = $true
            if ($Functions[$name].Count -eq 1) { $queue.Enqueue($Functions[$name][0].Body) }
        }
    }
}

function Get-WeakIt {
    param([System.IO.FileInfo]$File, [string]$RootPath)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$tokens, [ref]$errors)
    $relative = $File.FullName.Substring($RootPath.Length).TrimStart('\', '/').Replace('\', '/')
    if ($errors -and $errors.Count -gt 0) {
        throw "Parse error in ${relative}:$($errors[0].Extent.StartLineNumber): $($errors[0].Message)"
    }
    $its = $ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'It'
        }, $true)
    $functions = Get-FunctionTable $ast
    foreach ($it in $its) {
        $commands = @(Get-ReachedCommand -Ast $it -Functions $functions | Where-Object { $_ -ne $it })
        $shoulds = @($commands | Where-Object { $_.GetCommandName() -eq 'Should' })
        $mockAsserts = @($commands | Where-Object {
                $_.GetCommandName() -in 'Assert-MockCalled', 'Assert-VerifiableMock', 'Assert-VerifiableMocks'
            })
        $reason = $null
        if ($shoulds.Count -eq 0 -and $mockAsserts.Count -eq 0) {
            $reason = 'no-assertion'
        }
        elseif ($mockAsserts.Count -eq 0 -and @($shoulds | Where-Object { -not (Test-IsWeakShould $_) }).Count -eq 0) {
            $reason = 'weak-only'
        }
        if (-not $reason) { continue }

        $names = [System.Collections.Generic.List[string]]::new()
        $names.Add((Get-BlockName $it))
        $parent = $it.Parent
        while ($parent) {
            if ($parent -is [System.Management.Automation.Language.CommandAst] -and
                $parent.GetCommandName() -in 'Describe', 'Context') {
                $names.Insert(0, (Get-BlockName $parent))
            }
            $parent = $parent.Parent
        }
        [pscustomobject]@{
            File   = $relative
            Path   = ($names -join ' > ')
            Reason = $reason
            Line   = $it.Extent.StartLineNumber
        }
    }
}

function ConvertTo-JsonString {
    # Edition-independent JSON string literal: ConvertTo-Json on Windows
    # PowerShell 5.1 escapes '>' and quotes as >/', which would churn
    # the baseline whenever it is regenerated on the other edition.
    param([string]$Value)
    $sb = [System.Text.StringBuilder]::new('"')
    foreach ($ch in $Value.ToCharArray()) {
        switch ([int]$ch) {
            0x22 { $null = $sb.Append('\"'); continue }
            0x5C { $null = $sb.Append('\\'); continue }
            0x0A { $null = $sb.Append('\n'); continue }
            0x0D { $null = $sb.Append('\r'); continue }
            0x09 { $null = $sb.Append('\t'); continue }
            default {
                if ([int]$ch -lt 0x20) { $null = $sb.Append(('\u{0:x4}' -f [int]$ch)) }
                else { $null = $sb.Append($ch) }
            }
        }
    }
    $null = $sb.Append('"')
    return $sb.ToString()
}

function Exit-WithFailure {
    # Write-Error would be terminating under ErrorActionPreference Stop; report
    # on the output stream and set the exit code explicitly instead.
    param([string]$Message)
    Write-Host "Weak-It ratchet FAILED: $Message"
    exit 1
}

$rootPath = (Resolve-Path -LiteralPath $TestRoot).ProviderPath.TrimEnd('\', '/')
$files = @(Get-ChildItem -LiteralPath $rootPath -Recurse -File -Filter '*.Tests.ps1' |
    Sort-Object { $_.FullName.Substring($rootPath.Length).Replace('\', '/') } -CaseSensitive)
if ($files.Count -eq 0) {
    Exit-WithFailure "No *.Tests.ps1 files under $rootPath; refusing to report an empty suite as clean."
}

$weak = [System.Collections.Generic.List[object]]::new()
try {
    foreach ($file in $files) {
        foreach ($item in (Get-WeakIt -File $file -RootPath $rootPath)) { $weak.Add($item) }
    }
}
catch {
    Exit-WithFailure $_.Exception.Message
}

if ($PassThru) {
    $weak
    return
}

# current[file][path] = count. Keys compare case-insensitively, as check mode
# reads them, so two names differing only in case share one entry.
$current = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($item in $weak) {
    if (-not $current.ContainsKey($item.File)) {
        $current[$item.File] = [System.Collections.Generic.SortedDictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
    $byPath = $current[$item.File]
    if ($byPath.ContainsKey($item.Path)) { $byPath[$item.Path]++ } else { $byPath[$item.Path] = 1 }
}

function Get-FullPath {
    # [System.IO.File] resolves relative paths against the process directory,
    # which need not be the PowerShell location.
    param([string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Read-Baseline {
    # Returns @{ "<file>`n<path>" = count } (case-insensitive keys).
    param([string]$Path)
    $full = Get-FullPath $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        Exit-WithFailure "baseline not found: $full (create it with -Update)."
    }
    $map = @{}
    try {
        $data = [System.IO.File]::ReadAllText($full, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        if ($null -eq $data -or -not $data.PSObject.Properties['files'] -or $null -eq $data.files) {
            throw "it has no 'files' object"
        }
        foreach ($fileProp in $data.files.PSObject.Properties) {
            foreach ($pathProp in $fileProp.Value.PSObject.Properties) {
                $map["$($fileProp.Name)`n$($pathProp.Name)"] = [int]$pathProp.Value
            }
        }
    }
    catch {
        Exit-WithFailure "baseline $full is not valid: $($_.Exception.Message)"
    }
    return $map
}

if ($Update) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "comment": ' + (ConvertTo-JsonString 'Weak Pester Its allowed by tests/Powershell/_support/Test-WeakIt.ps1. Regenerate with -Update; never add entries by hand.') + ',')
    $lines.Add('  "files": {')
    $fileKeys = @($current.Keys)
    for ($f = 0; $f -lt $fileKeys.Count; $f++) {
        $lines.Add('    ' + (ConvertTo-JsonString $fileKeys[$f]) + ': {')
        $pathKeys = @($current[$fileKeys[$f]].Keys)
        for ($p = 0; $p -lt $pathKeys.Count; $p++) {
            $comma = if ($p -lt $pathKeys.Count - 1) { ',' } else { '' }
            $lines.Add('      ' + (ConvertTo-JsonString $pathKeys[$p]) + ': ' + $current[$fileKeys[$f]][$pathKeys[$p]] + $comma)
        }
        $comma = if ($f -lt $fileKeys.Count - 1) { ',' } else { '' }
        $lines.Add('    }' + $comma)
    }
    $lines.Add('  }')
    $lines.Add('}')
    $target = Get-FullPath $BaselinePath
    [System.IO.File]::WriteAllText($target, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    Write-Host "Weak-It baseline written: $($weak.Count) weak It(s) in $($current.Count) file(s) -> $target"
    exit 0
}

$allowed = Read-Baseline $BaselinePath
$problems = [System.Collections.Generic.List[string]]::new()

if ($BaseBaselinePath) {
    # The baseline may only go down: every entry must exist in the base branch's
    # baseline with at least the same count. Without this, -Update could add a
    # new weak It to the baseline and the check would pass.
    $baseAllowed = Read-Baseline $BaseBaselinePath
    foreach ($key in $allowed.Keys) {
        $baseCount = 0
        if ($baseAllowed.ContainsKey($key)) { $baseCount = $baseAllowed[$key] }
        if ($allowed[$key] -gt $baseCount) {
            $parts = $key -split "`n", 2
            $problems.Add("Baseline raised (base $baseCount, now $($allowed[$key])): $($parts[0]) :: $($parts[1]). The baseline may only go down; give the It a real assertion.")
        }
    }
}

$seen = @{}
foreach ($item in $weak) {
    $key = "$($item.File)`n$($item.Path)"
    $seen[$key] = 1 + [int]$seen[$key]
    $limit = 0
    if ($allowed.ContainsKey($key)) { $limit = $allowed[$key] }
    if ($seen[$key] -gt $limit) {
        $problems.Add("New weak It ($($item.Reason)): $($item.File):$($item.Line) :: $($item.Path)")
    }
}
foreach ($key in $allowed.Keys) {
    $have = 0
    if ($seen.ContainsKey($key)) { $have = $seen[$key] }
    if ($have -lt $allowed[$key]) {
        $parts = $key -split "`n", 2
        $problems.Add("Stale baseline entry (now $have, baseline $($allowed[$key])): $($parts[0]) :: $($parts[1]). Lower it with -Update.")
    }
}

if ($problems.Count -gt 0) {
    $problems | Sort-Object -CaseSensitive | ForEach-Object { Write-Host $_ }
    Exit-WithFailure "$($problems.Count) problem(s). Give new Its a real assertion; run Test-WeakIt.ps1 -Update only to lower the baseline."
}
$noAssertion = @($weak | Where-Object { $_.Reason -eq 'no-assertion' }).Count
$compared = ''
if ($BaseBaselinePath) { $compared = ' and does not exceed the base baseline' }
Write-Host "Weak-It ratchet: $($weak.Count) weak It(s) ($noAssertion with no assertion) across $($files.Count) test file(s); matches the baseline$compared."
exit 0
