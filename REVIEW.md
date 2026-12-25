# Review guide

What to look for when you review a change in this repository.

## Report first

1. A control listed in [docs/SECURITY.md](docs/SECURITY.md) is weaker, bypassed or no longer tested.
2. The contract between PowerShell and Python breaks: standard output is one JSON document, and the exit codes are 0, 1 and 2 ([docs/CLI-Reference.md](docs/CLI-Reference.md)).
3. A function with side effects does not call `ShouldProcess`, or a failure is reported as success.
4. A test passes without testing the change: it is skipped, it mocks the code under test, or it would also pass without the fix.
5. The README or `docs/` promises something the code does not do.

## Do not report

- The items under "Not a threat here" in [docs/SECURITY.md](docs/SECURITY.md).
- Features that the README lists as not implemented.
- Formatting that `flake8` or PSScriptAnalyzer accepts.

## Evidence

Give the file, the line and an input that goes wrong. If the change touches PowerShell, only the Windows checks in CI prove that it works: say whether they ran on the last commit.
