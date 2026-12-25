"""run_predictor.py says on stderr that --config-path is not used (AR-87)."""
import json
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "src" / "Python" / "run_predictor.py"
WARNING = {
    "warning": "UnusedArgument",
    "message": "--config-path is not used: run_predictor.py reads no AI configuration file.",
}


def run(*args: str) -> subprocess.CompletedProcess[str]:
    command = [sys.executable, str(SCRIPT), "--telemetrydatajson", '{"cpu_usage": 0.5}', *args]
    return subprocess.run(command, capture_output=True, text=True, timeout=120)


def warnings_in(stderr: str) -> list[dict]:
    """The one-line JSON objects on stderr; model-loading log lines are not JSON."""
    return [json.loads(line) for line in stderr.splitlines() if line.startswith('{"')]


@pytest.mark.parametrize("flag", [["--config-path", "missing.json"], ["--config-path="]], ids=["missing-file", "empty"])
def test_config_path_flag_warns(trained_model_dir, flag: list[str]) -> None:
    done = run("--server-name", "SRV62", "--model-dir", str(trained_model_dir), *flag)
    assert done.returncode == 0, done.stderr[-800:]
    assert json.loads(done.stdout)["server_name"] == "SRV62"
    assert warnings_in(done.stderr) == [WARNING]


def test_no_warning_without_the_flag(trained_model_dir) -> None:
    done = run("--server-name", "SRV62", "--model-dir", str(trained_model_dir))
    assert done.returncode == 0, done.stderr[-800:]
    assert warnings_in(done.stderr) == []


@pytest.mark.parametrize("server_name, code, error", [
    ("SRV62", 1, "ModelError"),
    ("bad;name", 2, "ValidationError"),
])
def test_warning_line_precedes_the_error_json(tmp_path, server_name: str, code: int, error: str) -> None:
    done = run("--server-name", server_name, "--model-dir", str(tmp_path / "missing"), "--config-path", "x.json")
    first, _, rest = done.stderr.partition("\n")
    assert (done.returncode, done.stdout) == (code, "")
    assert json.loads(first) == WARNING
    assert json.loads(rest)["error"] == error
