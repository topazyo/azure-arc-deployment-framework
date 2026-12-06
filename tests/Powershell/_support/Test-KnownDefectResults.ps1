# tests/Powershell/_support/Test-KnownDefectResults.ps1
#
# KnownDefect message check (PR-112). CI's "Verify KnownDefect tests still fail"
# step runs Pester with Filter.Tag = 'KnownDefect' and passes the NUnit XML it
# wrote here. Pester leaves filtered-out tests out of that file, so every
# test-case in it is a tagged test.
#
# Each tagged test must fail with its own defect's message, declared in
# known-defects.json as { "test": "<test-case name>", "message": "<regex>",
# "defect": "<AR-id and fixing PR>" } ("defect" is optional), in the file's one
# key, a "markers" array. Keys are compared case-sensitively.
#   test     the test-case name exactly as the XML writes it: the Describe,
#            Context and It names (data expanded) joined with '.'; compared
#            case-sensitively.
#   message  a .NET regex, matched case-sensitively against the failure message
#            as the XML writes it (a throw reads 'RuntimeException: <text>').
#            Line breaks read as LF: match them with \n or \s+, never \r\n. A
#            marker that matches an empty message (.*, ^, x|) is refused, so an
#            empty failure message never passes.
#   Two test-cases with the same name (also from two files) share one marker.
#
# Fails (exit 1) when a tagged test did not fail, has no marker, or failed with
# a message its marker does not match; when a marker names no tagged test; or
# when either file is missing or not valid. Lists every problem. A failing
# AfterAll leaves no failed test-case in the file, and a file that fails
# discovery leaves no element; the CI step checks failed blocks and containers.

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ResultPath,

    # Default set below: Windows PowerShell 5.1 leaves $PSScriptRoot empty
    # inside param-block defaults.
    [string]$ManifestPath
)

$ErrorActionPreference = 'Stop'
if (-not $ManifestPath) { $ManifestPath = Join-Path $PSScriptRoot 'known-defects.json' }

function ConvertTo-OneLine {
    param([string]$Text)
    # Every printed line goes through here: test names, keys and messages come
    # from the files, and a line break could start a '::' workflow command. It
    # removes the control characters XML and JSON can carry (tab, CR, LF, DEL,
    # U+0080-U+009F such as the one-byte CSI U+009B).
    return ($Text -replace '[\x00-\x1F\x7F-\x9F]', ' ')
}

function Get-Excerpt {
    param([string]$Text)
    $clean = $Text.Trim()
    if ($clean.Length -gt 200) { $clean = $clean.Substring(0, 200) + '...' }
    return $clean
}

$problems = [System.Collections.Generic.List[string]]::new()

$cases = $null
try {
    [xml]$xml = [System.IO.File]::ReadAllText($ResultPath)
    if ($null -eq $xml.DocumentElement -or $xml.DocumentElement.LocalName -ne 'test-results') {
        throw 'the root element is not test-results'
    }
    $cases = @($xml.SelectNodes('//test-case'))
}
catch {
    $problems.Add("Cannot read results: $ResultPath ($($_.Exception.GetType().Name))")
}

$markers = [System.Collections.Generic.Dictionary[string, regex]]::new([System.StringComparer]::Ordinal)
$manifest = $null
$manifestRead = $false
try {
    $manifest = [System.IO.File]::ReadAllText($ManifestPath) | ConvertFrom-Json
    $manifestRead = $true
}
catch {
    $problems.Add("Cannot read manifest: $ManifestPath ($($_.Exception.GetType().Name))")
}
# 'null', '[]' and an empty or blank file parse to $null without an error.
if ($manifestRead -and $manifest -isnot [System.Management.Automation.PSCustomObject]) {
    $problems.Add("Manifest $ManifestPath must hold a 'markers' array.")
}
elseif ($manifestRead) {
    $topExtra = @($manifest.PSObject.Properties.Name | Where-Object { $_ -cne 'markers' })
    if ($topExtra.Count -gt 0) { $problems.Add("Manifest $ManifestPath has unknown top-level key(s): $($topExtra -join ', ').") }
    $list = $manifest.PSObject.Properties['markers']
    if ($null -eq $list -or $list.Value -isnot [System.Array]) {
        $problems.Add("Manifest $ManifestPath must hold a 'markers' array.")
    }
    else {
        $index = 0
        foreach ($entry in $list.Value) {
            $where = "Manifest marker $index"
            $index++
            if ($entry -isnot [System.Management.Automation.PSCustomObject]) { $problems.Add("$where is not an object."); continue }
            $extra = @($entry.PSObject.Properties.Name | Where-Object { $_ -cnotin 'test', 'message', 'defect' })
            if ($extra.Count -gt 0) { $problems.Add("$where has unknown key(s): $($extra -join ', ')."); continue }
            $defect = $entry.PSObject.Properties['defect']
            if ($null -ne $defect -and ($defect.Value -isnot [string] -or $defect.Value -eq '')) {
                $problems.Add("$where has a 'defect' that is not a non-empty string."); continue
            }
            $test = $entry.PSObject.Properties['test']
            $message = $entry.PSObject.Properties['message']
            if ($null -eq $test -or $test.Value -isnot [string] -or $test.Value -eq '' -or
                $null -eq $message -or $message.Value -isnot [string] -or $message.Value -eq '') {
                $problems.Add("$where needs non-empty string 'test' and 'message'."); continue
            }
            if ($markers.ContainsKey($test.Value)) { $problems.Add("$where repeats test: $($test.Value)"); continue }
            try { $regex = [regex]::new($message.Value) }
            catch { $problems.Add("$where is not a valid regex: $($test.Value)"); continue }
            if ($regex.IsMatch('')) { $problems.Add("$where matches an empty message: $($test.Value)"); continue }
            $markers[$test.Value] = $regex
        }
    }
}

if ($null -ne $cases) {
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($case in $cases) {
        $name = [string]$case.GetAttribute('name')
        $null = $seen.Add($name)
        $result = [string]$case.GetAttribute('result')
        if ($result -cne 'Failure') { $problems.Add("KnownDefect test did not fail: $name [$result]; remove its tag and its marker."); continue }
        if (-not $markers.ContainsKey($name)) { $problems.Add("KnownDefect test has no marker in known-defects.json: $name"); continue }
        $node = $case.SelectSingleNode('failure/message')
        $text = if ($null -ne $node) { $node.InnerText } else { '' }
        if (-not $markers[$name].IsMatch($text)) {
            $problems.Add("KnownDefect test failed with a message that does not match its marker: $name :: $(Get-Excerpt $text)")
        }
    }
    foreach ($marked in $markers.Keys) {
        if (-not $seen.Contains($marked)) { $problems.Add("Marker names no tagged test: $marked") }
    }
}

foreach ($problem in $problems) { Write-Host (ConvertTo-OneLine $problem) }
if ($problems.Count -gt 0) {
    Write-Host "KnownDefect check: $($problems.Count) problem(s)."
    exit 1
}
Write-Host "KnownDefect check: $($cases.Count) tagged test(s), $($markers.Count) marker(s); each failed with its marker's message."
exit 0
