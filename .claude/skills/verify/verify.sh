#!/bin/bash
# Runs the checks that work on Linux and prints one line per check: PASS, FAIL or NOT RUN.
# NO INPUT means there was nothing to scan. REVIEW lists changed check or setup files.
# NOTE means that the checks ran on other versions than the pins: report it with the PASS.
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

# If the cloud VM lacks a tool this run needs, run the setup once per session. This never
# runs on a workstation: CLAUDE_CODE_REMOTE is true only in cloud sessions.
VENV=/opt/arc-venv
REPAIRED=/opt/arc-cloud/repair-attempted
missing_tools() {
  { wants python && [ ! -x "$VENV/bin/flake8" ]; } ||
    { wants powershell && ! command -v pwsh >/dev/null; } ||
    { wants secrets && ! command -v gitleaks >/dev/null; }
}
if [ "${CLAUDE_CODE_REMOTE:-}" = "true" ] && [ "$(id -u)" -eq 0 ] &&
  [ ! -e "$REPAIRED" ] && missing_tools; then
  echo "== a tool is missing: running scripts/cloud/setup.sh"
  bash scripts/cloud/setup.sh
  mkdir -p "$(dirname "$REPAIRED")" && touch "$REPAIRED"
fi

# pip ships its own CA list. The system list also holds any CA the VM's proxy needs.
if [ -z "${PIP_CERT:-}" ] && [ -r /etc/ssl/certs/ca-certificates.crt ]; then
  export PIP_CERT=/etc/ssl/certs/ca-certificates.crt
fi

# Succeeds when every "name==version" line in requirements.txt is what is installed.
# Otherwise it lists every difference.
pins_match() {
  "$PY" - <<'EOF'
import re, sys
from importlib.metadata import PackageNotFoundError, version

differs = []
for line in open("requirements.txt", encoding="utf-8"):
    pin = re.match(r"([A-Za-z0-9._-]+)==([^\s;#]+)", line)
    if pin:
        try:
            found = version(pin[1])
        except PackageNotFoundError:
            found = "not installed"
        if found != pin[2]:
            differs.append(f"{pin[1]} {found} (pin {pin[2]})")
if differs:
    sys.exit(", ".join(differs))
EOF
}

# A new linked worktree has no .venv, so try the main checkout's after the checkout's own.
main="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")"
PY=''
for candidate in "$VENV/bin/python" .venv/bin/python .venv/Scripts/python.exe \
  "$main/.venv/bin/python" "$main/.venv/Scripts/python.exe"; do
  [ -x "$candidate" ] && PY="$candidate" && break
done

# Where this branch left main; empty when the clone does not have origin/main.
base="$(git merge-base origin/main HEAD 2>/dev/null)"

# setup.py also names packages, and pins_match does not read it.
setup_py_changed() { [ -n "$base" ] && ! git diff --quiet "$base" -- setup.py; }

if wants python; then
  reason=''
  if [ -z "$PY" ]; then
    reason="no virtual environment found"
  elif [ "$PY" = "$VENV/bin/python" ] && { ! pins_match || setup_py_changed; }; then
    echo "== installing the versions in requirements.txt"
    "$PY" -m pip install -q --disable-pip-version-check --root-user-action=ignore \
      --only-binary=:all: -r requirements.txt && pins_match ||
      reason="the packages in requirements.txt could not be installed"
  elif ! differs="$(pins_match 2>&1)"; then
    summary+=("NOTE     $PY does not match requirements.txt: $differs")
  fi
  if [ -n "$reason" ]; then
    skip "flake8" "$reason"
    skip "pytest" "$reason"
  else
    check "flake8" "$PY" -m flake8 src/Python
    check "pytest ($("$PY" --version))" "$PY" -m pytest tests/Python -q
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
    commits="$(git rev-list --count origin/main..HEAD)"
    if [ "$commits" -eq 0 ]; then
      summary+=("NO INPUT gitleaks (commits since origin/main): the branch has no commits of its own")
    else
      check "gitleaks (commits since origin/main: $commits)" \
        gitleaks git . --redact --no-banner --log-opts="origin/main..HEAD"
    fi
    check "gitleaks (uncommitted changes)" gitleaks git . --redact --no-banner --pre-commit
    check "gitleaks (staged changes)" gitleaks git . --redact --no-banner --staged
  fi
fi

# A branch can change the rules it is checked against, so name those files for the reviewer.
if [ -z "$base" ]; then
  summary+=("NOT RUN  list of changed check files: no common commit with origin/main")
  not_run=1
else
  rules="$(git diff --name-only "$base" -- .github .gitleaks.toml \
    .gitleaksignore .flake8 setup.cfg setup.py tox.ini pytest.ini pyproject.toml requirements.txt \
    scripts/cloud .claude tests/Powershell/_support ':(glob)**/conftest.py' | tr '\n' ' ')"
  [ -z "$rules" ] || summary+=("REVIEW   this branch changes check or setup files: $rules")
fi

echo
echo "Summary for $(git rev-parse --short HEAD):"
printf '  %s\n' "${summary[@]}"
echo "  CI ONLY  Pester, Installer Smoke Test, the other supported Python versions"
[ "$failed" -eq 0 ] || exit 1
[ "$not_run" -eq 0 ] || exit 3
exit 0
