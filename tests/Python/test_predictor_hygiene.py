"""PR-82: ArcPredictor cache invalidation, non-finite feature values, stable learner alternatives.

AR-98: the in-process model cache (keyed by realpath(model_dir)) keeps, per entry, a fingerprint of
(artifact name, st_mtime_ns, st_size) for the nine artifacts load_models reads, taken before the loads.
A later instance uses the entry only while the fingerprint is unchanged; otherwise the whole load body
runs again, the AR-63 trust check included.
AR-106: prepare_features turns a value whose float() is not finite into 0.0 and logs a warning.
AR-107: ArcRemediationLearner.get_recommendation keeps at most two alternatives, deduplicated in
confidence order, so the result does not depend on PYTHONHASHSEED.
"""
import logging
import os
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path

import joblib
import numpy as np
import pytest

from Python.predictive import predictor as predictor_module
from Python.predictive.ArcRemediationLearner import ArcRemediationLearner
from Python.predictive.predictor import ArcPredictor

MODEL_TYPES = ("health_prediction", "anomaly_detection", "failure_prediction")
SUFFIXES = ("model", "scaler", "feature_importance")
SRC_DIR = Path(predictor_module.__file__).resolve().parents[2]
REAL_LOAD = joblib.load
TWO_SECONDS_NS = 2 * 10**9
STAT_TIME_FIELDS = ("st_atime", "st_mtime", "st_ctime", "st_atime_ns", "st_mtime_ns", "st_ctime_ns")
POSIX_ONLY = pytest.mark.skipif(
    os.name != "posix", reason="POSIX chmod and ctime; on Windows chmod sets only the read-only bit "
                               "and st_ctime is the creation time")


@pytest.fixture(autouse=True)
def _isolate_cache():
    ArcPredictor._model_cache.clear()
    yield
    ArcPredictor._model_cache.clear()


@pytest.fixture
def load_spy(monkeypatch):
    """Counts predictor.joblib.load calls; optional hooks run before each real load.

    On POSIX the loads receive the file object the trust check opened (PR-121); its .name is the
    artifact path, so calls and hooks see the path on both platforms.
    """
    calls = []
    hooks = []

    def spy(path, *args, **kwargs):
        name = str(getattr(path, "name", path))
        calls.append(name)
        for hook in hooks:
            hook(name)
        return REAL_LOAD(path, *args, **kwargs)

    monkeypatch.setattr(predictor_module.joblib, "load", spy)
    spy.calls = calls
    spy.hooks = hooks
    return spy


def _artifact(d, model_type, suffix):
    return os.path.join(str(d), f"{model_type}_{suffix}.pkl")


def _write_small_artifacts(d, tag="v1"):
    """Nine small pickles: load_models only needs objects, and a feature-importance dict.

    On POSIX each file is made 0o644, so its mode (which the AR-63 trust check reads) does not
    depend on the umask.
    """
    for model_type in MODEL_TYPES:
        joblib.dump({"model": model_type, "tag": tag}, _artifact(d, model_type, "model"))
        joblib.dump({"scaler": model_type, "tag": tag}, _artifact(d, model_type, "scaler"))
        joblib.dump({"names": ["f1"], "importances": [1.0], "algorithm": tag},
                    _artifact(d, model_type, "feature_importance"))
        if os.name == "posix":
            for suffix in SUFFIXES:
                os.chmod(_artifact(d, model_type, suffix), 0o644)


def _rewrite_with_new_size_same_mtime(path, obj=None):
    """Rewrite path (with obj, or its own object) at a different byte size; restore its st_mtime_ns."""
    before = os.stat(path)
    if obj is None:
        obj = REAL_LOAD(path)
    joblib.dump(obj, path, compress=3)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
    after = os.stat(path)
    assert after.st_size != before.st_size, "premise: the rewrite changes the size"
    assert after.st_mtime_ns == before.st_mtime_ns, "premise: the mtime is restored"


def _first_instance_loads_all(d, load_spy):
    first = ArcPredictor(str(d))
    assert len(load_spy.calls) == 9, "premise: the first instance loads all nine artifacts"
    assert sorted(first.models) == sorted(MODEL_TYPES), first.model_load_errors
    return first


# --- AR-98: cache fingerprint ------------------------------------------------------------------


def test_cache_reloads_after_artifacts_appear(tmp_path, trained_model_dir):
    """Card Proof 1: an empty-directory entry does not hide artifacts saved later in the process."""
    first = ArcPredictor(str(tmp_path))
    assert first.models == {}, "premise: the directory starts empty"
    for name in os.listdir(trained_model_dir):
        shutil.copy2(os.path.join(trained_model_dir, name), tmp_path)
    second = ArcPredictor(str(tmp_path))
    assert sorted(second.models) == sorted(MODEL_TYPES), second.model_load_errors


def test_unchanged_artifacts_are_served_from_cache(tmp_path, load_spy):
    _write_small_artifacts(tmp_path)
    first = _first_instance_loads_all(tmp_path, load_spy)
    second = ArcPredictor(str(tmp_path))
    assert len(load_spy.calls) == 9, "an unchanged directory must not be reloaded"
    assert second.models == first.models


@pytest.mark.parametrize("model_type", MODEL_TYPES)
def test_cache_reloads_when_only_mtime_changes(tmp_path, load_spy, model_type):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    path = _artifact(tmp_path, model_type, "scaler")
    before = os.stat(path)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + TWO_SECONDS_NS))
    after = os.stat(path)
    assert after.st_size == before.st_size, "premise: the size is unchanged"
    assert after.st_mtime_ns != before.st_mtime_ns, "premise: the mtime changed"
    ArcPredictor(str(tmp_path))
    assert len(load_spy.calls) > 9, f"a changed {model_type} scaler mtime must invalidate the cache entry"


@pytest.mark.parametrize("suffix", SUFFIXES)
def test_cache_reloads_when_only_size_changes(tmp_path, load_spy, suffix):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    _rewrite_with_new_size_same_mtime(_artifact(tmp_path, "failure_prediction", suffix))
    ArcPredictor(str(tmp_path))
    assert len(load_spy.calls) > 9, f"a changed {suffix} size must invalidate the cache entry"


def test_fingerprint_is_taken_before_artifacts_load(tmp_path, load_spy):
    """A change to an already-loaded artifact during the loads is seen by the next instance."""
    _write_small_artifacts(tmp_path)
    early = _artifact(tmp_path, "health_prediction", "model")
    fired = []

    def rewrite_loaded_artifact_once(path):
        if not fired and os.path.basename(path).startswith("failure_prediction_"):
            fired.append(path)
            _rewrite_with_new_size_same_mtime(early, {"model": "health_prediction", "tag": "v2"})

    load_spy.hooks.append(rewrite_loaded_artifact_once)
    first = ArcPredictor(str(tmp_path))
    load_spy.hooks.clear()
    assert len(fired) == 1, "premise: the rewrite ran once, during the first instance's loads"
    assert first.models["health_prediction"]["tag"] == "v1", "premise: the first instance loaded v1"
    second = ArcPredictor(str(tmp_path))
    assert second.models["health_prediction"]["tag"] == "v2"


def test_reload_reruns_model_dir_trust_check(tmp_path, monkeypatch, load_spy):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    _rewrite_with_new_size_same_mtime(_artifact(tmp_path, "health_prediction", "model"))
    calls = []

    def planted_refusal(self, artifact_paths):
        calls.append(list(artifact_paths))
        return "planted refusal"

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", planted_refusal)
    second = ArcPredictor(str(tmp_path))
    assert len(calls) == 1, "the reload must run the trust check once"
    assert second.models == {}
    for model_type in MODEL_TYPES:
        assert second.model_load_errors[model_type].startswith("Refused to load model artifacts")


def test_empty_model_dir_stays_a_cache_hit(tmp_path, monkeypatch):
    # The trust check runs only on a cache miss, on both platforms (a load count cannot tell: on POSIX
    # a file missing at the check is never passed to joblib.load, PR-121).
    real_check = ArcPredictor._model_dir_trust_problem
    runs = []

    def counting_check(self, artifact_paths):
        runs.append(True)
        return real_check(self, artifact_paths)

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", counting_check)
    ArcPredictor(str(tmp_path))
    assert len(runs) == 1, "premise: the first instance ran the trust check (a cache miss)"
    ArcPredictor(str(tmp_path))
    assert len(runs) == 1, "an unchanged empty directory must stay a cache hit"


def test_unstattable_artifact_does_not_raise(tmp_path, monkeypatch):
    """The fingerprint step records a stat error instead of raising.

    The trust check reads owner and mode from os.fstat of the files it opens (PR-121), so a denied
    os.stat of an artifact reaches only the fingerprint.
    """
    _write_small_artifacts(tmp_path)
    denied = os.path.realpath(_artifact(tmp_path, "anomaly_detection", "scaler"))
    real_stat = os.stat
    raised = []

    def stat_denying_one(path, *args, **kwargs):
        if os.path.realpath(os.fspath(path)) == denied:
            raised.append(path)
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_stat(path, *args, **kwargs)

    monkeypatch.setattr(predictor_module.os, "stat", stat_denying_one)
    predictor = ArcPredictor(str(tmp_path))
    assert raised, "the fingerprint must have stat'ed the denied artifact"
    assert sorted(predictor.models) == sorted(MODEL_TYPES)


def test_cache_key_is_realpath_of_noncanonical_spelling(tmp_path, load_spy):
    model_dir = tmp_path / "models"
    model_dir.mkdir()
    _write_small_artifacts(model_dir)
    canonical = os.path.realpath(str(model_dir))
    other_spelling = os.path.join(str(model_dir), "..", "models")
    assert other_spelling != canonical, "premise: the second spelling is not the realpath"
    _first_instance_loads_all(canonical, load_spy)
    second = ArcPredictor(other_spelling)
    assert canonical in ArcPredictor._model_cache
    assert other_spelling not in ArcPredictor._model_cache
    assert len(load_spy.calls) == 9, "the second spelling of the same directory must be a cache hit"
    assert sorted(second.models) == sorted(MODEL_TYPES)


def test_cache_reloads_after_artifact_is_removed(tmp_path, load_spy):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    os.remove(_artifact(tmp_path, "failure_prediction", "model"))
    second = ArcPredictor(str(tmp_path))
    assert "failure_prediction" not in second.models
    assert "failure_prediction" in second.model_load_errors


# --- PR-120: st_mode, st_uid, st_ctime_ns and the model directory in the fingerprint --------------


def _override_in_fingerprint(monkeypatch, target, field_index, value_for):
    """While _artifact_fingerprint runs, os.stat of target (by realpath) reports one field changed.

    The time fields are kept, so only that field differs; the trust check sees the real stat.
    Returns a list that gets one entry per changed stat result.
    """
    real_stat = os.stat
    real_fingerprint = ArcPredictor._artifact_fingerprint
    inside = []
    applied = []

    def fingerprint(self, model_types):
        inside.append(True)
        try:
            return real_fingerprint(self, model_types)
        finally:
            inside.pop()

    def fake_stat(path, *args, **kwargs):
        st = real_stat(path, *args, **kwargs)
        if not inside or os.path.realpath(os.fspath(path)) != target:
            return st
        fields = list(st[:10])
        fields[field_index] = value_for(st)
        applied.append(fields[field_index])
        return os.stat_result(fields, {name: getattr(st, name) for name in STAT_TIME_FIELDS})

    monkeypatch.setattr(ArcPredictor, "_artifact_fingerprint", fingerprint)
    monkeypatch.setattr(predictor_module.os, "stat", fake_stat)
    return applied


@pytest.mark.parametrize("which,field_index,value_for", [
    pytest.param("artifact", stat.ST_MODE, lambda st: st.st_mode ^ stat.S_IXUSR, id="artifact_st_mode"),
    pytest.param("artifact", stat.ST_UID, lambda st: st.st_uid + 1, id="artifact_st_uid"),
    pytest.param("dir", stat.ST_MODE, lambda st: st.st_mode ^ stat.S_IXGRP, id="model_dir_st_mode"),
    pytest.param("dir", stat.ST_UID, lambda st: st.st_uid + 1, id="model_dir_st_uid"),
])
def test_cache_reloads_when_only_one_stat_field_differs(tmp_path, monkeypatch, load_spy, which, field_index,
                                                       value_for):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    target = os.path.realpath(str(tmp_path) if which == "dir" else _artifact(tmp_path, "health_prediction", "model"))
    applied = _override_in_fingerprint(monkeypatch, target, field_index, value_for)
    second = ArcPredictor(str(tmp_path))
    assert applied, f"premise: the fingerprint stat'ed the {which} and saw the changed field"
    assert len(load_spy.calls) == 18, f"a changed {which} stat field must invalidate the cache entry"
    assert sorted(second.models) == sorted(MODEL_TYPES), second.model_load_errors


@POSIX_ONLY
def test_cache_reloads_after_artifact_chmod(tmp_path, load_spy):
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    path = _artifact(tmp_path, "anomaly_detection", "scaler")
    os.chmod(path, 0o600)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600, "premise: the chmod applied"
    ArcPredictor(str(tmp_path))
    assert len(load_spy.calls) == 18, "a chmod of an artifact must invalidate the cache entry"


@POSIX_ONLY
def test_cache_reloads_after_model_dir_chmod(tmp_path, load_spy):
    os.chmod(str(tmp_path), 0o755)
    _write_small_artifacts(tmp_path)
    _first_instance_loads_all(tmp_path, load_spy)
    os.chmod(str(tmp_path), 0o700)
    assert stat.S_IMODE(os.stat(str(tmp_path)).st_mode) == 0o700, "premise: the chmod applied"
    ArcPredictor(str(tmp_path))
    assert len(load_spy.calls) == 18, "a chmod of the model directory must invalidate the cache entry"


@POSIX_ONLY
def test_cache_reloads_after_same_size_rewrite_with_restored_mtime(tmp_path, load_spy):
    """PR-82 O4, partly: a same-size rewrite whose st_mtime_ns is restored is seen through st_ctime_ns."""
    _write_small_artifacts(tmp_path, tag="v1")
    first = _first_instance_loads_all(tmp_path, load_spy)
    assert first.models["health_prediction"]["tag"] == "v1", "premise: the first instance loaded v1"
    path = _artifact(tmp_path, "health_prediction", "model")
    before = os.stat(path)
    joblib.dump({"model": "health_prediction", "tag": "v2"}, path)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
    after = os.stat(path)
    for _ in range(200):  # a coarse ctime clock can tie; a chmod to the same mode moves only ctime
        if after.st_ctime_ns != before.st_ctime_ns:
            break
        time.sleep(0.01)
        os.chmod(path, stat.S_IMODE(before.st_mode))
        after = os.stat(path)
    assert after.st_size == before.st_size, "premise: the rewrite keeps the size"
    assert after.st_mtime_ns == before.st_mtime_ns, "premise: the mtime is restored"
    assert after.st_mode == before.st_mode and after.st_uid == before.st_uid, "premise: mode and owner kept"
    assert after.st_ctime_ns != before.st_ctime_ns, "premise: the ctime moved"
    second = ArcPredictor(str(tmp_path))
    assert second.models["health_prediction"]["tag"] == "v2", "a same-size rewrite must not serve the cached v1"


# --- PR-120: _artifact_path refuses a suffix outside _ARTIFACT_SUFFIXES --------------------------


def _path_predictor(model_dir):
    predictor = ArcPredictor.__new__(ArcPredictor)
    predictor.model_dir = str(model_dir)
    return predictor


@pytest.mark.parametrize("suffix", [
    pytest.param("other", id="other"),
    pytest.param("mode", id="mode"),
    pytest.param("", id="empty"),
    pytest.param("model.pkl", id="model.pkl"),
])
def test_artifact_path_refuses_unknown_suffix(tmp_path, suffix):
    with pytest.raises(ValueError):
        _path_predictor(tmp_path)._artifact_path("health_prediction", suffix)


def test_artifact_path_accepts_each_listed_suffix(tmp_path):
    predictor = _path_predictor(tmp_path)
    for suffix in SUFFIXES:
        assert predictor._artifact_path("health_prediction", suffix) == \
            f"{tmp_path}/health_prediction_{suffix}.pkl"


# --- AR-106: non-finite feature values -----------------------------------------------------------


def _bare_predictor():
    p = ArcPredictor.__new__(ArcPredictor)
    p.logger = logging.getLogger("pr82.prepare_features")
    p.feature_info = {"m": {"ordered_features": ["f"]}}
    return p


NON_FINITE = {"nan": "nan", "inf": "inf", "-inf": "-inf", "Infinity": "Infinity", "1e999": "1e999",
              "float_inf": float("inf"), "numpy_neg_inf": np.float64("-inf")}
FINITE = {"1.5": ("1.5", 1.5), "int_2": (2, 2.0), "1e308": ("1e308", 1e308), "-3": (-3, -3.0),
          "-0.5": ("-0.5", -0.5)}


@pytest.mark.parametrize("value", list(NON_FINITE.values()), ids=list(NON_FINITE))
def test_prepare_features_non_finite_values_default_to_zero(value):
    assert _bare_predictor().prepare_features({"f": value}, "m").tolist() == [[0.0]]


@pytest.mark.parametrize("value,expected", list(FINITE.values()), ids=list(FINITE))
def test_prepare_features_keeps_finite_values(value, expected):
    assert _bare_predictor().prepare_features({"f": value}, "m").tolist() == [[expected]]


def test_prepare_features_warns_on_non_finite_value(caplog):
    with caplog.at_level(logging.WARNING, logger="pr82.prepare_features"):
        out = _bare_predictor().prepare_features({"f": "inf"}, "m")
    assert out.tolist() == [[0.0]]
    warnings = [r.getMessage() for r in caplog.records if r.levelno == logging.WARNING]
    assert any("'f'" in m and "not finite" in m for m in warnings), warnings


# --- AR-107: learner alternatives ----------------------------------------------------------------

_CHILD = """
import importlib, logging, sys
sys.path.insert(0, sys.argv[1])
logging.disable(logging.CRITICAL)
module = importlib.import_module('Python.predictive.ArcRemediationLearner')
learner = module.ArcRemediationLearner({'success_pattern_threshold': 0.8, 'success_pattern_min_attempts': 5})
for action, rate in (('A1', .99), ('A2', .95), ('A3', .9), ('A4', .85)):
    learner.success_patterns[('E', action)] = {'success_rate': rate, 'total_attempts': 5}
print(module.__file__)
print(learner.get_recommendation({'error_type': 'E'})['alternative_actions'])
"""


def _learner(patterns):
    learner = ArcRemediationLearner({"success_pattern_threshold": 0.8, "success_pattern_min_attempts": 5})
    for action, rate in patterns:
        learner.success_patterns[("E", action)] = {"success_rate": rate, "total_attempts": 5}
    return learner


class _StubPredictor:
    def __init__(self, action, probability):
        self.action, self.probability, self.calls = action, probability, []

    def predict_failures(self, context):
        self.calls.append(context)
        return {"prediction": {"failure_probability": self.probability}, "recommended_action": self.action,
                "risk_level": "High", "feature_impacts": {}}


def _recommend_with_stub(patterns, stub, caplog):
    learner = _learner(patterns)
    learner.predictor = stub
    with caplog.at_level(logging.ERROR):
        rec = learner.get_recommendation({"error_type": "E"})
    assert len(stub.calls) == 1, "the stub predictor must have been asked"
    assert not [r for r in caplog.records if "Error calling ArcPredictor" in r.getMessage()]
    return rec


def test_alternatives_stable_across_hash_seeds():
    """Card Proof 3: the same patterns give the same alternatives under PYTHONHASHSEED 1-5."""
    results = {}
    for seed in ("1", "2", "3", "4", "5"):
        env = dict(os.environ, PYTHONHASHSEED=seed)
        done = subprocess.run([sys.executable, "-c", _CHILD, str(SRC_DIR)], env=env,
                              capture_output=True, text=True, timeout=120)
        assert done.returncode == 0, done.stderr
        module_file, alternatives = done.stdout.strip().splitlines()
        assert Path(module_file).resolve().is_relative_to(SRC_DIR), module_file
        results[seed] = alternatives
    assert set(results.values()) == {"['A2', 'A3']"}, results


def test_alternatives_follow_confidence_order():
    rec = _learner([("Zeta", .99), ("Mid", .95), ("Alpha", .9), ("Beta", .85)]).get_recommendation(
        {"error_type": "E"})
    assert rec["recommended_action"] == "Zeta", "premise: the highest rate is the top recommendation"
    assert rec["alternative_actions"] == ["Mid", "Alpha"]


def test_alternatives_deduplicated_keeping_first(caplog):
    rec = _recommend_with_stub([("A1", .99), ("A2", .95), ("A3", .9)], _StubPredictor("A2", 0.92), caplog)
    assert rec["recommended_action"] == "A1"
    assert rec["alternative_actions"] == ["A2", "A3"]


def test_alternatives_dedupe_keeps_first_of_separated_duplicates(caplog):
    rec = _recommend_with_stub([("A1", .99), ("Y", .96), ("X", .95)], _StubPredictor("X", 0.97), caplog)
    assert rec["recommended_action"] == "A1"
    assert rec["alternative_actions"] == ["X", "Y"]


def test_alternatives_include_predictor_action(caplog):
    """Positive control for the stub rows: a fresh predictor action reaches the alternatives."""
    rec = _recommend_with_stub([("A1", .99), ("A2", .9)], _StubPredictor("Fresh", 0.95), caplog)
    assert set(rec["alternative_actions"]) == {"Fresh", "A2"}
