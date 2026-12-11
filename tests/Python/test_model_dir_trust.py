"""PR-67 (AR-63): ArcPredictor refuses to unpickle models from an untrusted directory.

joblib.load runs pickle, which executes code. On POSIX, ArcPredictor must refuse a model
directory or artifact that is group- or world-writable, owned by a uid other than the one
the process acts as (os.geteuid) or root, or an artifact symlink that resolves outside the model
directory. The refusal is recorded in model_load_errors and nothing is unpickled.

Every artifact here is a canary pickle: unpickling it calls _canary_hit, which records a
tag in CANARY_HITS. The trusted-directory row proves the canary fires, so an empty
CANARY_HITS in a refusal row means nothing was unpickled.

The POSIX rows need POSIX modes and uids. On Windows the check is not applied (PR-66's
PowerShell wrappers check the directory ACL; AD-8 records the direct-CLI gap), so they are
skipped there, and one Windows row pins that a trusted directory still loads.
"""
import os
import stat

import pytest

from Python.predictive import predictor as predictor_module
from Python.predictive.predictor import ArcPredictor

POSIX_ONLY = pytest.mark.skipif(
    os.name != "posix",
    reason="POSIX modes and uids; on Windows PR-66 checks the model directory ACL (AD-8)",
)
WINDOWS_ONLY = pytest.mark.skipif(
    os.name == "posix", reason="pins that the POSIX-only check is not applied on Windows"
)

MODEL_TYPES = ("health_prediction", "anomaly_detection", "failure_prediction")
SUFFIXES = ("model", "scaler", "feature_importance")
ARTIFACTS = tuple(f"{t}_{s}.pkl" for t in MODEL_TYPES for s in SUFFIXES)
REFUSED_PREFIX = "Refused to load model artifacts"
STAT_TIME_FIELDS = ("st_atime", "st_mtime", "st_ctime", "st_atime_ns", "st_mtime_ns", "st_ctime_ns")

CANARY_HITS = []


def _canary_hit(tag):
    CANARY_HITS.append(tag)
    return {"canary": tag}


class _Canary:
    """Pickles as a call to the module-level _canary_hit (by reference, not by value)."""

    def __init__(self, tag):
        self.tag = tag

    def __reduce__(self):
        return (_canary_hit, (self.tag,))


@pytest.fixture(autouse=True)
def _isolate():
    ArcPredictor._model_cache.clear()
    CANARY_HITS.clear()
    yield
    ArcPredictor._model_cache.clear()
    CANARY_HITS.clear()


def _chmod(path, mode):
    os.chmod(path, mode)
    assert stat.S_IMODE(os.stat(path).st_mode) == mode, f"premise: {path} is {oct(mode)}"


def _write_canary(path, tag, mode=0o644):
    import joblib
    joblib.dump(_Canary(tag), path)
    if mode is not None:
        _chmod(path, mode)


def _model_dir(tmp_path, dir_mode=0o755, artifact_modes=None, artifacts=ARTIFACTS, name="models"):
    """A model directory whose artifacts are canaries; modes set by chmod, never by mkdir(mode=).

    dir_mode=None leaves every mode as created (the Windows row).
    """
    artifact_modes = artifact_modes or {}
    d = tmp_path / name
    d.mkdir()
    for artifact in artifacts:
        mode = None if dir_mode is None else artifact_modes.get(artifact, 0o644)
        _write_canary(str(d / artifact), artifact[:-4], mode)
    if dir_mode is not None:
        _chmod(str(d), dir_mode)
    return d


def _assert_refused(p, reason):
    assert CANARY_HITS == [], f"unpickled despite refusal: {CANARY_HITS}"
    assert p.models == {} and p.scalers == {}
    assert set(p.model_load_errors) == set(MODEL_TYPES)
    for model_type in MODEL_TYPES:
        assert p.model_load_errors[model_type].startswith(REFUSED_PREFIX)
        assert reason in p.model_load_errors[model_type]


def _assert_not_refused(p):
    for err in p.model_load_errors.values():
        assert not err.startswith(REFUSED_PREFIX), err


def _fake_owner_stat(monkeypatch, uid_for):
    """Wrap os.stat so selected paths (matched by realpath) report another owner.

    Returns the list of realpaths the wrapper was asked about.
    """
    real_stat = os.stat
    calls = []

    def fake_stat(path, *args, **kwargs):
        st = real_stat(path, *args, **kwargs)
        resolved = os.path.realpath(os.fspath(path))
        calls.append(resolved)
        uid = uid_for(resolved)
        if uid is None:
            return st
        fields = list(st[:10])
        fields[stat.ST_UID] = uid
        return os.stat_result(fields, {name: getattr(st, name) for name in STAT_TIME_FIELDS})

    monkeypatch.setattr(predictor_module.os, "stat", fake_stat)
    return calls


@pytest.fixture
def real_uid():
    # Owner rows fake another uid as real_uid + 1, which is never 0 (root), so they hold
    # under root too; the effective-uid row needs a non-root owner and skips under root.
    return os.geteuid()


@POSIX_ONLY
def test_world_writable_model_dir_is_not_unpickled(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o777)
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "writable")


@POSIX_ONLY
def test_group_writable_model_dir_is_refused(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o775)
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "group-writable")


@POSIX_ONLY
def test_world_writable_only_model_dir_is_refused(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o757)
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "world-writable")


@POSIX_ONLY
def test_group_writable_artifact_is_refused(tmp_path):
    d = _model_dir(tmp_path, artifact_modes={"health_prediction_scaler.pkl": 0o664})
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "health_prediction_scaler.pkl is group-writable")


@POSIX_ONLY
def test_world_writable_artifact_is_refused(tmp_path):
    d = _model_dir(tmp_path, artifact_modes={"failure_prediction_model.pkl": 0o646})
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "failure_prediction_model.pkl is world-writable")


@POSIX_ONLY
def test_model_dir_owned_by_another_user_is_refused(tmp_path, monkeypatch, real_uid):
    d = _model_dir(tmp_path)
    real_dir = os.path.realpath(str(d))
    calls = _fake_owner_stat(monkeypatch, lambda path: real_uid + 1 if path == real_dir else None)
    p = ArcPredictor(model_dir=str(d))
    assert real_dir in calls, "the wrapped os.stat was never asked about the model directory"
    _assert_refused(p, f"{real_dir} is owned by uid {real_uid + 1}")


@POSIX_ONLY
def test_owner_is_compared_with_effective_uid(tmp_path, monkeypatch, real_uid):
    # A setuid or capability wrapper acts as another uid than the one that started it:
    # files owned by the real (invoking) uid must not be trusted by the effective uid.
    if real_uid == 0:
        pytest.skip("root-owned files are trusted by design; this row needs a non-root owner")
    d = _model_dir(tmp_path)
    assert os.stat(str(d)).st_uid == real_uid, "premise: the model directory is ours"
    geteuid_calls = []

    def fake_geteuid():
        geteuid_calls.append(True)
        return real_uid + 1

    monkeypatch.setattr(predictor_module.os, "geteuid", fake_geteuid)
    monkeypatch.setattr(predictor_module.os, "getuid", lambda: real_uid)
    p = ArcPredictor(model_dir=str(d))
    assert geteuid_calls, "the check never asked for the effective uid"
    _assert_refused(p, f"is owned by uid {real_uid}")


@POSIX_ONLY
def test_artifact_owned_by_another_user_is_refused(tmp_path, monkeypatch, real_uid):
    d = _model_dir(tmp_path)
    target = os.path.realpath(str(d / "anomaly_detection_model.pkl"))
    calls = _fake_owner_stat(monkeypatch, lambda path: real_uid + 1 if path == target else None)
    p = ArcPredictor(model_dir=str(d))
    assert target in calls, "the wrapped os.stat was never asked about the artifact"
    _assert_refused(p, f"anomaly_detection_model.pkl is owned by uid {real_uid + 1}")


@POSIX_ONLY
def test_root_owned_artifacts_are_accepted(tmp_path, monkeypatch, real_uid):
    d = _model_dir(tmp_path)
    under = os.path.realpath(str(d))
    geteuid_calls = []

    def fake_geteuid():
        geteuid_calls.append(True)
        return real_uid + 1

    monkeypatch.setattr(predictor_module.os, "geteuid", fake_geteuid)
    calls = _fake_owner_stat(
        monkeypatch, lambda path: 0 if path == under or path.startswith(under + os.sep) else None
    )
    p = ArcPredictor(model_dir=str(d))
    assert geteuid_calls, "the check never asked for the effective uid"
    assert under in calls
    assert {os.path.join(under, a) for a in ARTIFACTS} <= set(calls)
    _assert_not_refused(p)
    assert len(CANARY_HITS) == len(ARTIFACTS)


@POSIX_ONLY
def test_artifact_symlink_outside_model_dir_is_refused(tmp_path):
    # The outside directory shares the model directory's name as a prefix, so a
    # string-prefix containment test would wrongly accept it.
    outside = _model_dir(tmp_path, artifacts=["evil.pkl"], name="models_evil")
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    (d / "health_prediction_model.pkl").symlink_to(outside / "evil.pkl")
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "outside the model directory")


@POSIX_ONLY
def test_symlink_to_writable_target_inside_model_dir_is_refused(tmp_path):
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    _write_canary(str(d / "real_health.pkl"), "real_health", 0o646)
    (d / "health_prediction_model.pkl").symlink_to(d / "real_health.pkl")
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "health_prediction_model.pkl is world-writable")


@POSIX_ONLY
def test_writable_feature_importance_file_is_refused(tmp_path):
    d = _model_dir(tmp_path, artifact_modes={"anomaly_detection_feature_importance.pkl": 0o666})
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "anomaly_detection_feature_importance.pkl is")


@POSIX_ONLY
def test_refusal_recorded_for_every_model_type_without_raising(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o757)
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "world-writable")
    for model_type in MODEL_TYPES:
        assert p.feature_info[model_type] == {
            "ordered_features": [], "importances_map": None, "algorithm": "Unknown"}
    result = p.predict_health({})
    assert result["error"] == "ModelNotLoaded"
    assert "world-writable" in result["details"]


@POSIX_ONLY
def test_trusted_model_dir_loads_and_canary_fires(tmp_path):
    d = _model_dir(tmp_path)
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)
    assert set(p.models) == set(MODEL_TYPES)


@POSIX_ONLY
def test_setgid_dir_and_readonly_artifacts_are_accepted(tmp_path):
    modes = {a: (0o600 if i % 2 else 0o444) for i, a in enumerate(ARTIFACTS)}
    d = _model_dir(tmp_path, dir_mode=0o2750, artifact_modes=modes)
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert len(CANARY_HITS) == len(ARTIFACTS)


@POSIX_ONLY
def test_symlink_inside_model_dir_is_accepted(tmp_path):
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    _write_canary(str(d / "real_health.pkl"), "real_health")
    (d / "health_prediction_model.pkl").symlink_to(d / "real_health.pkl")
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert "real_health" in CANARY_HITS


@POSIX_ONLY
def test_missing_artifacts_keep_file_not_found_path(tmp_path):
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a.startswith("health_prediction")])
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert set(p.model_load_errors) == {"anomaly_detection", "failure_prediction"}
    assert "health_prediction_model" in CANARY_HITS


@POSIX_ONLY
def test_nonexistent_model_dir_keeps_file_not_found_path(tmp_path):
    p = ArcPredictor(model_dir=str(tmp_path / "absent"))
    assert set(p.model_load_errors) == set(MODEL_TYPES)
    _assert_not_refused(p)


@POSIX_ONLY
def test_trained_fixture_dir_is_not_group_or_world_writable(trained_model_dir):
    # Premise for every row that loads conftest's trained_model_dir on POSIX: under a
    # umask that leaves the group or world write bit (e.g. 002), ArcModelTrainer's output
    # is refused by design, and those rows would fail for that reason.
    mode = stat.S_IMODE(os.stat(str(trained_model_dir)).st_mode)
    old_umask = os.umask(0)
    os.umask(old_umask)
    assert mode & 0o022 == 0, (
        f"trained_model_dir is {oct(mode)} under umask {oct(old_umask)}; "
        "ArcPredictor refuses group- or world-writable model directories (PR-67)"
    )


@WINDOWS_ONLY
def test_windows_trusted_dir_loads_without_posix_check(tmp_path):
    d = _model_dir(tmp_path, dir_mode=None)
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)
