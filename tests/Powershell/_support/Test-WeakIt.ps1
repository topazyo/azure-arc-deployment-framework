# tests/Powershell/_support/Test-WeakIt.ps1
#
# Weak-It ratchet (AR-81). Parse-only: it reads *.Tests.ps1 files with the
# PowerShell parser and never runs them, so it is safe to run anywhere.
#
# A Pester It is "weak" when it has no assertion at all, or when every assertion
# it makes is one of these, which pass for almost any output:
#   Should -Not -BeNullOrEmpty    Should -Not -BeNull    Should -Not -Throw
#   Should -BeOfType              Should -BeGreaterOrEqual 0
# Any other Should operator (including Should -Invoke), Assert-MockCalled and
# Assert-VerifiableMock count as real assertions. A `throw` inside an It is not
# counted: in this suite it appears only in Mock bodies.
#
# Check mode (default) fails (exit 1) when:
#   - an It is weak and the baseline does not list it (a new weak It), or a key
#     occurs more often than the baseline allows;
#   - the baseline lists a weak It that is gone or no longer weak (stale: lower
#     the baseline with -Update in the same PR, so a fixed It cannot regress);
#   - a test file fails to parse, no test files are found, or the baseline is
#     missing or inconsistent (its total differs from the sum of its entries).
# -Update rewrites the baseline from the current tree; review its diff.
# -PassThru emits one object per weak It and skips the baseline entirely.
#
# Baseline keys are the test file path relative to -TestRoot (forward slashes)
# and the Describe/Context/It names joined with ' > '. An It with -ForEach or
# -TestCases is one key. Renaming a weak It therefore needs -Update.

[CmdletBinding()]
param(
    # Defaults are set below: Windows PowerShell 5.1 leaves $PSScriptRoot empty
    # inside param-block defaults.
    [string]$TestRoot,

    [string]$BaselinePath,

    [switch]$Update,

    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $TestRoot) { $TestRoot = Join-Path $PSScriptRoot '..' }
if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot 'weak-it-baseline.json' }

$astNs = 'System.Management.Automation.Language'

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
    return ($Ast -is [System.Management.Automation.Language.ConstantExpressionAst] -and
        $Ast.Value -is [ValueType] -and $Ast.Value -eq 0)
}

function Test-IsWeakShould {
    param($ShouldAst)
    $names = @($ShouldAst.CommandElements |
        Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
        ForEach-Object { $_.ParameterName.ToLowerInvariant() })
    $not = $names -contains 'not'
    if ($names -contains 'beoftype') { return $true }
    if ($not -and ($names -contains 'benullorempty' -or $names -contains 'benull' -or $names -contains 'throw')) {
        return $true
    }
    if (-not $not -and $names -contains 'begreaterorequal') {
        $arg = Get-ParameterArgument $ShouldAst 'BeGreaterOrEqual'
        if (-not $arg) { $arg = Get-ParameterArgument $ShouldAst 'ExpectedValue' }
        if (Test-IsZeroLiteral $arg) { return $true }
    }
    return $false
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
    foreach ($it in $its) {
        $commands = @($it.FindAll({
                    param($n)
                    $n -is [System.Management.Automation.Language.CommandAst]
                }, $true) | Where-Object { $_ -ne $it })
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

# current[file][path] = count, both levels ordinal-sorted.
$current = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($item in $weak) {
    if (-not $current.ContainsKey($item.File)) {
        $current[$item.File] = [System.Collections.Generic.SortedDictionary[string, int]]::new([System.StringComparer]::Ordinal)
    }
    $byPath = $current[$item.File]
    if ($byPath.ContainsKey($item.Path)) { $byPath[$item.Path]++ } else { $byPath[$item.Path] = 1 }
}

if ($Update) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "comment": ' + (ConvertTo-JsonString 'Weak Pester Its allowed by tests/Powershell/_support/Test-WeakIt.ps1. Regenerate with -Update; never add entries by hand.') + ',')
    $lines.Add('  "total": ' + $weak.Count + ',')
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
    [System.IO.File]::WriteAllText($BaselinePath, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    Write-Host "Weak-It baseline written: $($weak.Count) weak It(s) in $($current.Count) file(s) -> $BaselinePath"
    exit 0
}

if (-not (Test-Path -LiteralPath $BaselinePath -PathType Leaf)) {
    Exit-WithFailure "baseline not found: $BaselinePath (create it with -Update)."
}
try {
    $baseline = Get-Content -LiteralPath $BaselinePath -Raw | ConvertFrom-Json
    $null = $baseline.total, $baseline.files
}
catch {
    Exit-WithFailure "baseline $BaselinePath is not valid: $($_.Exception.Message)"
}
$allowed = @{}
$sum = 0
foreach ($fileProp in $baseline.files.PSObject.Properties) {
    foreach ($pathProp in $fileProp.Value.PSObject.Properties) {
        $allowed["$($fileProp.Name)`n$($pathProp.Name)"] = [int]$pathProp.Value
        $sum += [int]$pathProp.Value
    }
}

$problems = [System.Collections.Generic.List[string]]::new()
if ($sum -ne [int]$baseline.total) {
    $problems.Add("Baseline is inconsistent: total is $($baseline.total) but its entries sum to $sum. Regenerate it with -Update.")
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
Write-Host "Weak-It ratchet: $($weak.Count) weak It(s) ($noAssertion with no assertion) across $($files.Count) test file(s); matches the baseline."
exit 0
