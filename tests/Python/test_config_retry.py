"""AR-108 (PR-65): six dead helpers are gone from resilience.py, and the engine's config read retries PermissionError.

PermissionError is injected by replacing ``open`` as invoke_ai_engine sees it, never with a real directory: opening a
directory raises PermissionError on Windows but IsADirectoryError on Linux.
"""
from __future__ import annotations

import builtins
import inspect
import json
import os
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.common.resilience as resilience  # noqa: E402
import Python.invoke_ai_engine as engine_cli  # noqa: E402
from Python.common.resilience import ErrorCategory, ExitCode  # noqa: E402

CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
REMOVED = ("with_timeout", "TimeoutException", "TransientException",
           "emit_error_no_exit", "safe_json_loads", "safe_file_read")
MODEL_ARTIFACTS = tuple(f"{model_type}_{suffix}.pkl"
                        for model_type in ("health_prediction", "anomaly_detection", "failure_prediction")
                        for suffix in ("model", "scaler", "feature_importance"))


class FlakyOpen:
    """Stands in for ``open`` inside invoke_ai_engine: the first ``failures`` opens of ``path`` raise ``exc``.

    Paths are compared resolved, because main() opens os.path.realpath(os.path.abspath(--configpath)).
    """

    def __init__(self, path, failures, exc):
        self.path = os.path.realpath(path)
        self.failures = failures
        self.exc = exc
        self.opens = 0
        self.real_open = builtins.open

    def __call__(self, file, *args, **kwargs):
        if isinstance(file, (str, os.PathLike)) and os.path.realpath(file) == self.path:
            self.opens += 1
            if self.opens <= self.failures:
                raise self.exc(f"injected {self.exc.__name__}")
        return self.real_open(file, *args, **kwargs)


@pytest.fixture
def sleeps(monkeypatch):
    recorded = []
    monkeypatch.setattr(resilience.time, "sleep", recorded.append)
    return recorded


@pytest.fixture
def config_file(tmp_path):
    path = tmp_path / "ai_config.json"
    path.write_text(json.dumps({"aiComponents": {"probe": 1}}), encoding="utf-8")
    return path


def flaky(monkeypatch, path, failures, exc):
    fake = FlakyOpen(path, failures, exc)
    monkeypatch.setattr(engine_cli, "open", fake, raising=False)
    return fake


class TestDeadHelpersRemoved:

    @pytest.mark.parametrize("name", REMOVED)
    def test_dead_helper_removed(self, name):
        assert not hasattr(resilience, name)

    def test_default_retryable_exceptions(self):
        default = inspect.signature(resilience.retry_with_backoff).parameters["retryable_exceptions"].default
        assert default == (ConnectionError, TimeoutError)


class TestLoadConfigRetry:

    def test_load_config_retries_permission_error(self, monkeypatch, sleeps, config_file):
        fake = flaky(monkeypatch, config_file, 1, PermissionError)
        assert engine_cli.load_config_with_retry(str(config_file)) == {"aiComponents": {"probe": 1}}
        assert fake.opens == 2
        assert sleeps == [0.5]

    def test_permission_error_exhausts_after_three_attempts(self, monkeypatch, sleeps, config_file):
        fake = flaky(monkeypatch, config_file, 99, PermissionError)
        with pytest.raises(PermissionError):
            engine_cli.load_config_with_retry(str(config_file))
        assert fake.opens == 3
        assert sleeps == [0.5, 1.0]

    @pytest.mark.parametrize("exc", [ConnectionError, TimeoutError], ids=lambda exc: exc.__name__)
    def test_base_retries_kept(self, monkeypatch, sleeps, config_file, exc):
        fake = flaky(monkeypatch, config_file, 1, exc)
        assert engine_cli.load_config_with_retry(str(config_file)) == {"aiComponents": {"probe": 1}}
        assert fake.opens == 2

    @pytest.mark.parametrize("exc", [FileNotFoundError, IsADirectoryError], ids=lambda exc: exc.__name__)
    def test_other_oserror_not_retried(self, monkeypatch, sleeps, config_file, exc):
        fake = flaky(monkeypatch, config_file, 99, exc)
        with pytest.raises(exc):
            engine_cli.load_config_with_retry(str(config_file))
        assert fake.opens == 1
        assert sleeps == []

    @pytest.mark.parametrize("data", [b"{bad", b"\x81{}"], ids=["badjson", "undecodable"])
    def test_invalid_json_not_retried(self, monkeypatch, sleeps, tmp_path, data):
        bad = tmp_path / "bad.json"
        bad.write_bytes(data)
        fake = flaky(monkeypatch, bad, 0, PermissionError)
        with pytest.raises(ValueError):
            engine_cli.load_config_with_retry(str(bad))
        assert fake.opens == 1
        assert sleeps == []


class TestEngineConfigRetry:
    """main() reads the config through the retrying loader."""

    @staticmethod
    def run_main(monkeypatch, tmp_path, config):
        models = tmp_path / "models"
        models.mkdir()
        for name in MODEL_ARTIFACTS:
            (models / name).write_text("dummy")
        monkeypatch.setattr(sys, "argv", ["invoke_ai_engine.py", "--servername", "SRV01",
                                          "--configpath", str(config), "--modeldir", str(models)])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine") as engine_class:
            engine_class.return_value.analyze_deployment_risk.return_value = {
                "overall_risk": {"score": 0.1, "level": "Low"}}
            with pytest.raises(SystemExit) as exc:
                engine_cli.main()
        return exc.value.code, engine_class

    def test_engine_permission_error_after_retries_exits_1(self, monkeypatch, sleeps, tmp_path, capsys):
        config = CONFIG_PATH
        fake = flaky(monkeypatch, config, 99, PermissionError)
        code, engine_class = self.run_main(monkeypatch, tmp_path, config)
        envelope = json.loads(capsys.readouterr().err)
        assert code == ExitCode.GENERAL_ERROR
        assert envelope["error"] == ErrorCategory.INTERNAL
        assert envelope["details"]["exception_type"] == "PermissionError"
        assert fake.opens == 3
        engine_class.assert_not_called()

    def test_engine_recovers_after_one_permission_error(self, monkeypatch, sleeps, tmp_path):
        config = CONFIG_PATH
        fake = flaky(monkeypatch, config, 1, PermissionError)
        code, engine_class = self.run_main(monkeypatch, tmp_path, config)
        assert fake.opens == 2
        assert sleeps == [0.5]
        assert code == ExitCode.SUCCESS
        engine_class.assert_called_once()
