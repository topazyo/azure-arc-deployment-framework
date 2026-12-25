#!/bin/bash
# Setup script for a Claude Code cloud environment (Ubuntu 24.04, x86_64, runs as root).
#
# Load it in the environment dialog at claude.ai/code: Setup script > Choose file.
# It installs what the image lacks for this repository: the pinned Python packages,
# PowerShell, PSScriptAnalyzer and gitleaks.
#
# Rules it follows:
# - It always exits 0, because a non-zero exit can stop the session from starting. Each
#   step records its result in /opt/arc-cloud/status, and verify.sh reports a missing
#   tool as NOT RUN, so a failed step stays visible.
# - It must finish in under five minutes, or the environment is not cached. Steps run in
#   parallel and each has a time limit.
# - It reads no environment variables from the dialog (they are not set yet), needs no
#   credentials and does not depend on where the repository is cloned.
# - Each downloaded binary is checked against a pinned SHA-256 before it is used.
# - It can run again safely: finished steps are skipped.

# The setup_* functions run through "bash -c" in run_step, which ShellCheck cannot see.
# shellcheck disable=SC2317

set -uo pipefail

if [ "$(uname -s)" != "Linux" ] || [ "$(id -u)" -ne 0 ]; then
  echo "setup.sh is for the cloud VM (Linux, root). Nothing was changed." >&2
  exit 0
fi

readonly STATE=/opt/arc-cloud
readonly VENV=/opt/arc-venv
readonly PS_MODULES=/usr/local/share/powershell/Modules

# Keep these pins equal to requirements.txt. If they drift, verify.sh has to install the
# repository's versions in every session.
readonly PY_PINS="numpy==2.4.6 pandas==3.1.2 scikit-learn==1.9.1 scipy==1.17.1 joblib==1.6.0 jsonschema==4.23.0"
# The dev extras in setup.py, with the same ranges.
readonly PY_DEV="pytest>=6.0.0 pytest-cov>=2.12.0 black>=21.5b2 flake8>=3.9.0 mypy>=0.910"

readonly PWSH_VERSION=7.6.10
readonly PWSH_URL="https://packages.microsoft.com/ubuntu/24.04/prod/pool/main/p/powershell/powershell_${PWSH_VERSION}-1.deb_amd64.deb"
readonly PWSH_SHA256=81a5a944702b116ea74c88b01ba5f1f46b1cd7c42c36d85e1bae90de1230b4d1

readonly PSSA_VERSION=1.25.0
readonly PSSA_URL="https://www.powershellgallery.com/api/v2/package/PSScriptAnalyzer/${PSSA_VERSION}"
readonly PSSA_SHA256=14e634c828eb98efb9f40b2918ba90f139ed5eccdf663a2a747736d996995d60

# The version CI pins in .github/workflows/security.yml.
readonly GITLEAKS_VERSION=8.30.1
readonly GITLEAKS_URL="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz"
readonly GITLEAKS_SHA256=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb

export DEBIAN_FRONTEND=noninteractive
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 PIP_ROOT_USER_ACTION=ignore
# pip ships its own CA list. The system list also holds any CA the VM's proxy needs.
if [ -z "${PIP_CERT:-}" ] && [ -r /etc/ssl/certs/ca-certificates.crt ]; then
  export PIP_CERT=/etc/ssl/certs/ca-certificates.crt
fi

mkdir -p "$STATE"
rm -f "$STATE"/*.result
WORK="$(mktemp -d)" || exit 0
trap 'rm -rf "$WORK"' EXIT
export STATE WORK

# download URL SHA256 FILE
download() {
  curl -fsSL --retry 2 --connect-timeout 15 --max-time 120 -o "$3" "$1" || return 1
  echo "$2  $3" | sha256sum --check --status || {
    echo "checksum mismatch: $1" >&2
    rm -f "$3"
    return 1
  }
}

# Only one step may use apt at a time. The package lists are refreshed only when the
# lists already on the image are not enough.
apt_install() {
  (
    flock 9
    dpkg --configure -a >/dev/null 2>&1 # finish an install that a time limit interrupted
    apt-get install -y -qq --no-install-recommends "$@" >/dev/null 2>&1 ||
      {
        # One unreachable third-party source must not stop the install.
        apt-get update -qq
        apt-get install -y -qq --no-install-recommends "$@" >/dev/null
      }
  ) 9>"$WORK/apt.lock"
}

setup_python() {
  local py='' candidate
  for candidate in python3.13 python3.12 python3.11 python3; do
    if command -v "$candidate" >/dev/null &&
      "$candidate" -c 'import sys; sys.exit(not (3, 11) <= sys.version_info[:2] <= (3, 13))'; then
      py="$candidate"
      break
    fi
  done
  [ -n "$py" ] || { echo "no Python 3.11 to 3.13 found" >&2; return 1; }

  if ! "$VENV/bin/python" -m pip --version >/dev/null 2>&1; then
    rm -rf /opt/arc-venv
    "$py" -m venv "$VENV" >/dev/null 2>&1 || {
      rm -rf /opt/arc-venv
      apt_install "$(basename "$(readlink -f "$(command -v "$py")")")-venv" && "$py" -m venv "$VENV"
    } || return 1
  fi
  # Wheels only: a source build could pass the five-minute limit.
  # shellcheck disable=SC2086 # both are lists of requirements, split on purpose
  "$VENV/bin/python" -m pip install -q --only-binary=:all: $PY_PINS $PY_DEV
}

setup_powershell() {
  if [ "$(pwsh --version 2>/dev/null)" != "PowerShell $PWSH_VERSION" ]; then
    download "$PWSH_URL" "$PWSH_SHA256" "$WORK/powershell.deb" || return 1
    chmod 755 "$WORK" && apt_install "$WORK/powershell.deb" || return 1
  fi
  pwsh --version
}

setup_pssa() {
  local target="$PS_MODULES/PSScriptAnalyzer/$PSSA_VERSION"
  [ -f "$target/PSScriptAnalyzer.psd1" ] && return 0
  download "$PSSA_URL" "$PSSA_SHA256" "$WORK/pssa.zip" || return 1
  rm -rf "$target" # an incomplete copy; a complete one returned above
  mkdir -p "$WORK/pssa" "$(dirname "$target")" || return 1
  python3 -m zipfile -e "$WORK/pssa.zip" "$WORK/pssa" && mv "$WORK/pssa" "$target" &&
    chmod -R a+rX "$PS_MODULES"
}

setup_gitleaks() {
  [ "$(gitleaks version 2>/dev/null)" = "$GITLEAKS_VERSION" ] && return 0
  download "$GITLEAKS_URL" "$GITLEAKS_SHA256" "$WORK/gitleaks.tgz" || return 1
  tar -xzf "$WORK/gitleaks.tgz" -C "$WORK" gitleaks &&
    install -m 755 "$WORK/gitleaks" /usr/local/bin/gitleaks
}

# run_step NAME LIMIT_SECONDS: runs setup_NAME and records "NAME ok|FAILED SECONDS".
run_step() {
  local name="$1" limit="$2" start=$SECONDS result=ok
  timeout --kill-after=5 "$limit" bash -c "set -uo pipefail; setup_$name" \
    >"$STATE/$name.log" 2>&1 || result=FAILED
  echo "$name $result $((SECONDS - start))s" >"$STATE/$name.result"
}

# The steps run under timeout in child shells, so they need the functions and pins.
export VENV PS_MODULES PY_PINS PY_DEV PWSH_VERSION PWSH_URL PWSH_SHA256
export PSSA_VERSION PSSA_URL PSSA_SHA256 GITLEAKS_VERSION GITLEAKS_URL GITLEAKS_SHA256
export -f download apt_install setup_python setup_powershell setup_pssa setup_gitleaks

run_step python 220 &
run_step powershell 200 &
run_step pssa 130 &
run_step gitleaks 130 &
wait

cat "$STATE"/*.result >"$STATE/status"
echo "total ${SECONDS}s" >>"$STATE/status"
cat "$STATE/status"
for log in "$STATE"/*.log; do
  name="$(basename "$log" .log)"
  if grep -q " FAILED " "$STATE/$name.result" 2>/dev/null; then
    echo "--- $name failed; last lines of $log:"
    tail -n 15 "$log"
  fi
done

# Optional: personal preferences that do not belong in this public repository.
# In your own copy of this script (not in the committed one), uncomment and edit the
# block. Claude Code loads the file as user instructions. Put no secrets in it: anyone
# who uses the environment can read the setup script.
#
# mkdir -p ~/.claude
# cat >~/.claude/CLAUDE.md <<'EOF'
# - Your preference here.
# EOF

exit 0
