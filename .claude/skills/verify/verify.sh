#!/bin/bash
# Runs the checks that work on Linux and prints one line per check: PASS, FAIL or NOT RUN.
# Exit code: 0 all passed, 1 a check failed, 3 nothing failed but a check could not run.
#
# Pester and the installer smoke test need Windows. CI runs them; this script never does.
#
# Usage: bash .claude/skills/verify/verify.sh [all|python|powershell|secrets]

set -uo pipefail

ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || exit 1
cd "$ROOT" || exit 1

want="${1:-all}"
case "$want" in
  all | python | powershell | secrets) ;;
  *) echo "usage: verify.sh [all|python|powershell|secrets]" >&2; exit 1 ;;
esac

failed=0
not_run=0
summary=()

# check NAME COMMAND...: runs the command and records PASS or FAIL.
check() {
  local name="$1"
  shift
  echo "== $name"
  if "$@"; then
    summary+=("PASS     $name")
  else
    summary+=("FAIL     $name")
    failed=1
  fi
}

skip() {
  summary+=("NOT RUN  $1: $2")
  not_run=1
}

wants() { [ "$want" = all ] || [ "$want" = "$1" ]; }

# On a fresh cloud VM without the cached environment, install the tools first. This never
# runs on a workstation: CLAUDE_CODE_REMOTE is true only in cloud sessions.
VENV=/opt/arc-venv
if [ "${CLAUDE_CODE_REMOTE:-}" = "true" ] && [ "$(id -u)" -eq 0 ]; then
  if [ ! -x "$VENV/bin/flake8" ] || ! command -v pwsh >/dev/null || ! command -v gitleaks >/dev/null; then
    echo "== tools are missing: running scripts/cloud/setup.sh"
    bash scripts/cloud/setup.sh
  fi
fi

PY=''
for candidate in "$VENV/bin/python" .venv/bin/python .venv/Scripts/python.exe; do
  [ -x "$candidate" ] && PY="$candidate" && break
done

if wants python; then
  if [ -z "$PY" ]; then
    skip "flake8" "no virtual environment found"
    skip "pytest" "no virtual environment found"
  else
    # Match the checkout's pins when this branch changed them (cloud VM only).
    if [ "$PY" = "$VENV/bin/python" ]; then
      stamp="$VENV/.requirements.sha256"
      if ! sha256sum --check --status "$stamp" 2>/dev/null; then
        rm -f "$stamp"
        if "$PY" -m pip install -q --disable-pip-version-check --root-user-action=ignore -r requirements.txt; then
          sha256sum "$ROOT/requirements.txt" "$ROOT/setup.py" >"$stamp"
        else
          summary+=("FAIL     install requirements.txt")
          failed=1
        fi
      fi
    fi
    check "flake8" "$PY" -m flake8 src/Python
    check "pytest" "$PY" -m pytest tests/Python -q
  fi
fi

if wants powershell; then
  # shellcheck disable=SC2016 # PowerShell expands these, not Bash
  if ! command -v pwsh >/dev/null; then
    skip "PSScriptAnalyzer" "pwsh is not installed"
  elif ! pwsh -NoProfile -Command 'if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) { exit 1 }'; then
    skip "PSScriptAnalyzer" "the module is not installed"
  else
    check "PSScriptAnalyzer (Error severity)" pwsh -NoProfile -Command '
      $ErrorActionPreference = "Stop"
      $files = @(Get-ChildItem -Path ./src/Powershell -Recurse -File -Include *.ps1, *.psm1, *.psd1)
      if ($files.Count -eq 0) { Write-Host "no PowerShell files found"; exit 1 }
      $results = @(Invoke-ScriptAnalyzer -Path ./src/Powershell -Recurse -Severity Error)
      $results | Format-Table -AutoSize RuleName, ScriptName, Line, Message | Out-Host
      Write-Host "$($files.Count) files, $($results.Count) Error-severity findings"
      exit [int]($results.Count -gt 0)'
  fi
fi

if wants secrets; then
  # Scans this branch's own commits and the uncommitted changes, not the whole history:
  # the history holds synthetic test values, and CI scans each pull request anyway.
  if ! command -v gitleaks >/dev/null; then
    skip "gitleaks" "gitleaks is not installed"
  elif ! git rev-parse --verify --quiet origin/main >/dev/null; then
    skip "gitleaks" "origin/main is not in this clone; run: git fetch origin main"
  else
    check "gitleaks (commits since origin/main)" \
      gitleaks git . --redact --no-banner --log-opts="origin/main..HEAD"
    check "gitleaks (uncommitted changes)" gitleaks git . --redact --no-banner --pre-commit
    check "gitleaks (staged changes)" gitleaks git . --redact --no-banner --staged
  fi
fi

echo
echo "Summary for $(git rev-parse --short HEAD):"
printf '  %s\n' "${summary[@]}"
echo "  CI ONLY  Pester, Installer Smoke Test, Python 3.11 and 3.13"
[ "$failed" -eq 0 ] || exit 1
[ "$not_run" -eq 0 ] || exit 3
exit 0
