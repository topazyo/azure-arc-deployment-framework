<#
.SYNOPSIS
Quotes arguments into one command-line string for a native Windows process.

.DESCRIPTION
A command line reaches the process unchanged (Start-Process joins -ArgumentList with
spaces and does no quoting), so every argument must already be quoted the way the target program parses
its command line. This function applies the rules that the Microsoft C runtime and
CommandLineToArgvW use, which Python follows:

- a run of backslashes followed by a double quote is doubled, and the quote is escaped;
- a run of backslashes at the end of the argument is doubled, because the closing quote
  follows it;
- every other backslash is left as it is;
- each argument is wrapped in double quotes, so spaces, tabs and empty arguments survive.

An argument that contains a NUL character is refused: the operating system ends the
command line at the first NUL, which would silently drop every later argument. The error
names the argument's position, not its value.

Use it only for programs that parse their command line with those rules (python.exe and
other C/C++ programs). cmd.exe and batch files parse differently.

.PARAMETER Argument
The arguments, in order. A $null element is passed as an empty argument.

.OUTPUTS
System.String. The quoted arguments joined by single spaces, or an empty string when no
argument is given.

.EXAMPLE
ConvertTo-NativeArgumentString -Argument @('C:\Program Files\app.py', '--path', 'C:\data\')
# "C:\Program Files\app.py" "--path" "C:\data\\"
#>
function ConvertTo-NativeArgumentString {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [AllowEmptyCollection()]
        [string[]]$Argument
    )

    $quoted = for ($index = 0; $index -lt $Argument.Count; $index++) {
        $value = [string]$Argument[$index]
        if ($value.IndexOf([char]0) -ge 0) {
            throw "Native argument $index contains a NUL character, which would end the command line early."
        }
        # Double each backslash run that ends at a quote and escape the quote. Then double
        # the run at the very end (\z, not $: $ also matches before a final newline), which
        # the closing quote would otherwise escape.
        $escaped = $value -replace '(\\*)"', '$1$1\"'
        $escaped = $escaped -replace '(\\+)\z', '$1$1'
        '"' + $escaped + '"'
    }

    return (@($quoted) -join ' ')
}
