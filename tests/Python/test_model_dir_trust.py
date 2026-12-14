"""PR-67 (AR-63): ArcPredictor refuses to unpickle models from an untrusted directory.

joblib.load runs pickle, which executes code. On POSIX, ArcPredictor must refuse a model
directory or artifact that is group- or world-writable, owned by a uid other than the one
the process acts as (os.geteuid) or root, or an artifact that is a symlink (PR-121: artifacts
are opened with O_NOFOLLOW relative to the opened model directory, owner and mode come from
fstat of the open descriptors, and the loads read those same open files). The refusal is
recorded in model_load_errors and nothing is unpickled.

Every artifact here is a canary pickle: unpickling it calls _canary_hit, which records a
tag in CANARY_HITS. The trusted-directory row proves the canary fires, so an empty
CANARY_HITS in a refusal row means nothing was unpickled.

The POSIX rows need POSIX modes and uids. On Windows the check is not applied (PR-66's
PowerShell wrappers check the directory ACL; AD-8 records the direct-CLI gap), so they are
skipped there, and one Windows row pins that a trusted directory still loads.
"""
import errno
import gc
import os
import stat
import warnings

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


def _model_dir(tmp_path, dir_mode=0o755, artifact_modes=None, artifacts=ARTIFACTS, name="models",
               tag_prefix=""):
    """A model directory whose artifacts are canaries; modes set by chmod, never by mkdir(mode=).

    dir_mode=None leaves every mode as created (the Windows row). Each canary's tag is
    tag_prefix + the artifact name without .pkl.
    """
    artifact_modes = artifact_modes or {}
    d = tmp_path / name
    d.mkdir()
    for artifact in artifacts:
        mode = None if dir_mode is None else artifact_modes.get(artifact, 0o644)
        _write_canary(str(d / artifact), tag_prefix + artifact[:-4], mode)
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


class _CheckCalls(list):
    """Realpaths os.fstat reported on while _model_dir_trust_problem ran; .entered counts its runs."""

    entered = 0


def _fake_owner_fstat(monkeypatch, d, uid_for):
    """Wrap os.fstat so selected files (matched by realpath) report another owner.

    The check reads owner and mode from os.fstat of its open descriptors (PR-121), so the wrapper
    names each descriptor by its (st_dev, st_ino), mapped to a realpath from a scan of d and its
    entries taken before the instance runs. Returns the realpaths fstat reported on while the trust
    check ran (PR-82 R14).
    """
    real_fstat = os.fstat
    real_check = ArcPredictor._model_dir_trust_problem
    by_inode = {}
    for p in [str(d)] + [os.path.join(str(d), n) for n in os.listdir(str(d))]:
        st = os.stat(p)
        by_inode[(st.st_dev, st.st_ino)] = os.path.realpath(p)
    calls = _CheckCalls()
    inside = []

    def check(self, artifact_paths):
        calls.entered += 1
        inside.append(True)
        try:
            return real_check(self, artifact_paths)
        finally:
            inside.pop()

    def fake_fstat(fd, *args, **kwargs):
        st = real_fstat(fd, *args, **kwargs)
        resolved = by_inode.get((st.st_dev, st.st_ino))
        if inside and resolved is not None:
            calls.append(resolved)
        uid = None if resolved is None else uid_for(resolved)
        if uid is None:
            return st
        fields = list(st[:10])
        fields[stat.ST_UID] = uid
        return os.stat_result(fields, {name: getattr(st, name) for name in STAT_TIME_FIELDS})

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", check)
    monkeypatch.setattr(predictor_module.os, "fstat", fake_fstat)
    return calls


class _Seam:
    """Runs action once, right after the nth call of the wrapped function returns (PR-121 F3).

    Counts only calls made while _model_dir_trust_problem runs, by call order, never by flags.
    """

    def __init__(self, nth, action):
        self.nth, self.action, self.calls, self.fired = nth, action, 0, 0


def _install_seam(monkeypatch, name, seam):
    """Wrap predictor's os.<name> (os.open or os.fstat) with seam, active only inside the trust check."""
    real = getattr(os, name)
    real_check = ArcPredictor._model_dir_trust_problem
    inside = []

    def check(self, artifact_paths):
        inside.append(True)
        try:
            return real_check(self, artifact_paths)
        finally:
            inside.pop()

    def wrapped(*args, **kwargs):
        result = real(*args, **kwargs)
        if inside:
            seam.calls += 1
            if seam.calls == seam.nth:
                seam.fired += 1
                seam.action()
        return result

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", check)
    monkeypatch.setattr(predictor_module.os, name, wrapped)


def _after_check(monkeypatch, action):
    """Run action once, right after _model_dir_trust_problem returns; returns a list of firings."""
    real_check = ArcPredictor._model_dir_trust_problem
    fired = []

    def check(self, artifact_paths):
        result = real_check(self, artifact_paths)
        if not fired:
            fired.append(True)
            action()
        return result

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", check)
    return fired


def _replace(path, write):
    """Put a new inode at path: write(tmp) writes a sibling temp file, then os.replace (F4)."""
    before = os.lstat(path).st_ino if os.path.lexists(path) else None
    tmp = path + ".swap"
    write(tmp)
    os.replace(tmp, path)
    assert os.lstat(path).st_ino != before, "premise: the swap put a new inode at the path"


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
    calls = _fake_owner_fstat(monkeypatch, d, lambda path: real_uid + 1 if path == real_dir else None)
    p = ArcPredictor(model_dir=str(d))
    assert calls.entered == 1, "premise: the trust check ran once"
    assert real_dir in calls, "the wrapped os.fstat never reported on the model directory"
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
    calls = _fake_owner_fstat(monkeypatch, d, lambda path: real_uid + 1 if path == target else None)
    p = ArcPredictor(model_dir=str(d))
    assert calls.entered == 1, "premise: the trust check ran once"
    assert target in calls, "the wrapped os.fstat never reported on the artifact"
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
    calls = _fake_owner_fstat(
        monkeypatch, d, lambda path: 0 if path == under or path.startswith(under + os.sep) else None
    )
    p = ArcPredictor(model_dir=str(d))
    assert geteuid_calls, "the check never asked for the effective uid"
    assert calls.entered == 1, "premise: the trust check ran once"
    assert under in calls, "the trust check never fstat'ed the model directory"
    assert {os.path.join(under, a) for a in ARTIFACTS} <= set(calls), "the trust check skipped an artifact"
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
    _assert_refused(p, "health_prediction_model.pkl is a symlink")


@POSIX_ONLY
def test_symlink_to_writable_target_inside_model_dir_is_refused(tmp_path):
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    _write_canary(str(d / "real_health.pkl"), "real_health", 0o646)
    (d / "health_prediction_model.pkl").symlink_to(d / "real_health.pkl")
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "health_prediction_model.pkl is a symlink")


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
@pytest.mark.parametrize("target", ["to_file", "dangling"])
def test_symlink_inside_model_dir_is_refused(tmp_path, target):
    # PR-121: artifacts are opened with O_NOFOLLOW, so any artifact symlink is refused, even one to a
    # trusted file in the same directory (base loaded it), and a dangling one (base treated it as missing).
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    if target == "to_file":
        _write_canary(str(d / "real_health.pkl"), "real_health")
    (d / "health_prediction_model.pkl").symlink_to(d / "real_health.pkl")
    assert os.path.exists(str(d / "real_health.pkl")) == (target == "to_file"), "premise: link target"
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "health_prediction_model.pkl is a symlink")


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


# --- PR-120: symlinked model directory (guard rows; base already accepts it) -------------------


@POSIX_ONLY
def test_symlinked_model_dir_loads(tmp_path):
    d = _model_dir(tmp_path)
    link = tmp_path / "link"
    link.symlink_to(d)
    p = ArcPredictor(model_dir=str(link))
    _assert_not_refused(p)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)


@POSIX_ONLY
def test_symlinked_model_dir_with_in_dir_artifact_symlink_is_refused(tmp_path):
    # PR-121: the symlinked directory itself still opens (test_symlinked_model_dir_loads), but the
    # artifact symlink inside it is refused by O_NOFOLLOW (base loaded it).
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"])
    _write_canary(str(d / "real_health.pkl"), "real_health")
    (d / "health_prediction_model.pkl").symlink_to(d / "real_health.pkl")
    link = tmp_path / "link"
    link.symlink_to(d)
    p = ArcPredictor(model_dir=str(link))
    _assert_refused(p, "health_prediction_model.pkl is a symlink")


@POSIX_ONLY
def test_symlinked_model_dir_with_writable_target_is_refused(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o777)
    link = tmp_path / "link"
    link.symlink_to(d)
    p = ArcPredictor(model_dir=str(link))
    _assert_refused(p, f"{os.path.realpath(str(d))} is group-writable")


# --- PR-120: an OSError other than FileNotFoundError refuses instead of raising ----------------


def _skip_as_root():
    if os.geteuid() == 0:
        pytest.skip("root bypasses directory search permission")


@POSIX_ONLY
@pytest.mark.parametrize("suffix", ["model", "feature_importance"])
def test_looping_artifact_symlink_is_refused_without_raising(tmp_path, suffix):
    name = f"health_prediction_{suffix}.pkl"
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != name])
    loop = d / name
    loop.symlink_to(loop)
    with pytest.raises(OSError) as raised:
        os.stat(str(loop))
    assert raised.value.errno == errno.ELOOP, "premise: stat on the artifact fails with ELOOP"
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, f"{name} is a symlink")


@POSIX_ONLY
def test_unsearchable_model_dir_is_refused_without_raising(tmp_path):
    _skip_as_root()
    d = _model_dir(tmp_path)
    _chmod(str(d), 0o600)
    try:
        with pytest.raises(PermissionError):
            os.stat(str(d / ARTIFACTS[0]))
        p = ArcPredictor(model_dir=str(d))
    finally:
        _chmod(str(d), 0o755)
    _assert_refused(p, "could not be checked")


@POSIX_ONLY
def test_unsearchable_parent_is_refused_without_raising(tmp_path):
    _skip_as_root()
    parent = tmp_path / "parent"
    parent.mkdir()
    d = _model_dir(parent)
    _chmod(str(parent), 0o600)
    try:
        with pytest.raises(PermissionError):
            os.stat(str(d))
        p = ArcPredictor(model_dir=str(d))
    finally:
        _chmod(str(parent), 0o755)
    _assert_refused(p, "models could not be checked")


@POSIX_ONLY
def test_model_dir_that_is_a_file_is_refused_without_raising(tmp_path):
    f = tmp_path / "notadir"
    f.write_text("x")
    _chmod(str(f), 0o644)
    p = ArcPredictor(model_dir=str(f))
    # The refusal names the directory itself (F7): without O_DIRECTORY the file would open, and the
    # first artifact open would be refused instead.
    _assert_refused(p, f"{os.path.realpath(str(f))} could not be checked")
    _assert_refused(p, os.strerror(errno.ENOTDIR))


# --- PR-120: a refusal is never served from the cache -------------------------------------------


@POSIX_ONLY
def test_refusal_is_not_served_from_cache(tmp_path, monkeypatch, real_uid):
    if real_uid == 0:
        pytest.skip("root-owned artifacts are accepted, so a faked effective uid cannot refuse them")
    d = _model_dir(tmp_path)
    geteuid_calls = []

    def other_euid():
        geteuid_calls.append(True)
        return real_uid + 1

    with monkeypatch.context() as m:
        m.setattr(predictor_module.os, "geteuid", other_euid)
        first = ArcPredictor(model_dir=str(d))
    assert geteuid_calls, "premise: the check asked for the faked effective uid"
    _assert_refused(first, f"is owned by uid {real_uid}")
    assert os.path.realpath(str(d)) not in ArcPredictor._model_cache, "a refusal must not be cached"
    second = ArcPredictor(model_dir=str(d))
    _assert_not_refused(second)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)


@POSIX_ONLY
def test_refused_then_fixed_dir_loads_in_same_process(tmp_path):
    d = _model_dir(tmp_path, dir_mode=0o777)
    first = ArcPredictor(model_dir=str(d))
    _assert_refused(first, "is group-writable")
    _chmod(str(d), 0o755)
    second = ArcPredictor(model_dir=str(d))
    _assert_not_refused(second)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)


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


# --- PR-121: the bytes checked are the bytes unpickled ------------------------------------------


def _assert_all_originals_loaded(p):
    assert "evil" not in CANARY_HITS and not any(t.startswith("evil") for t in CANARY_HITS), CANARY_HITS
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS), CANARY_HITS
    _assert_not_refused(p)


def _write_evil(path, mode):
    def write(tmp):
        _write_canary(tmp, "evil", mode)
    return write


@POSIX_ONLY
@pytest.mark.parametrize("swap", ["world_writable_file", "symlink_outside"])
def test_artifact_swapped_after_check_is_not_unpickled(tmp_path, monkeypatch, swap):
    # Card Proof: a swap after the check and before the load. The check holds each artifact open, so
    # the load reads the checked file and the swapped-in pickle never runs (base loaded it).
    d = _model_dir(tmp_path)
    target = str(d / "health_prediction_model.pkl")
    if swap == "world_writable_file":
        action = lambda: _replace(target, _write_evil(target, 0o666))  # noqa: E731
    else:
        (tmp_path / "outside").mkdir()
        evil = str(tmp_path / "outside" / "evil.pkl")
        _write_canary(evil, "evil")
        action = lambda: _replace(target, lambda tmp: os.symlink(evil, tmp))  # noqa: E731
    fired = _after_check(monkeypatch, action)
    p = ArcPredictor(model_dir=str(d))
    assert fired == [True], "premise: the swap ran once, after the check"
    _assert_all_originals_loaded(p)


@POSIX_ONLY
def test_model_dir_swapped_after_check_is_not_unpickled(tmp_path, monkeypatch):
    # A writer of the model directory's parent renames the checked directory away and a writable one
    # into its place after the check; the loads still read the checked directory's files.
    d = _model_dir(tmp_path)
    evil = _model_dir(tmp_path, dir_mode=0o777, name="evil", tag_prefix="evil-")
    before = os.stat(str(d)).st_ino

    def swap():
        os.rename(str(d), str(tmp_path / "moved"))
        os.rename(str(evil), str(d))
        assert os.stat(str(d)).st_ino != before, "premise: another directory is at the path"

    fired = _after_check(monkeypatch, swap)
    p = ArcPredictor(model_dir=str(d))
    assert fired == [True], "premise: the swap ran once, after the check"
    _assert_all_originals_loaded(p)


@POSIX_ONLY
@pytest.mark.parametrize("what", ["artifact", "dir"])
def test_missing_at_check_is_not_loaded_when_created_later(tmp_path, monkeypatch, what):
    # A file missing when the check runs is reported missing; one created after the check is never
    # unpickled (no fallback to opening the path; base opened it by path).
    if what == "artifact":
        d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "failure_prediction_model.pkl"])
        late = str(d / "failure_prediction_model.pkl")
        action = lambda: _write_canary(late, "late")  # noqa: E731
        missing_types = {"failure_prediction"}
    else:
        d = tmp_path / "models"
        action = lambda: _model_dir(tmp_path, tag_prefix="late-")  # noqa: E731
        missing_types = set(MODEL_TYPES)
    fired = _after_check(monkeypatch, action)
    p = ArcPredictor(model_dir=str(d))
    assert fired == [True], "premise: the late file was created once, after the check"
    assert os.path.exists(str(d / "failure_prediction_model.pkl")), "premise: the late file exists"
    assert not any(t.startswith("late") for t in CANARY_HITS), CANARY_HITS
    assert set(p.model_load_errors) == missing_types
    for model_type in missing_types:
        assert "No such file or directory" in p.model_load_errors[model_type]


@POSIX_ONLY
def test_unchecked_artifact_is_not_loaded_by_path(tmp_path, monkeypatch):
    # With the check patched out, no artifact was opened by it; a load never falls back to the path
    # on POSIX (F13: it raises KeyError instead of unpickling an unchecked file).
    d = _model_dir(tmp_path)
    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", lambda self, paths: None)
    with pytest.raises(KeyError):
        ArcPredictor(model_dir=str(d))
    assert CANARY_HITS == []


def _open_fds_under(root):
    """Descriptors of this process whose target lies under root (Linux /proc/self/fd)."""
    found = []
    for fd in os.listdir("/proc/self/fd"):
        try:
            target = os.readlink(f"/proc/self/fd/{fd}")
        except OSError:
            continue
        if target == root or target.startswith(root + os.sep):
            found.append(target)
    return found


LINUX_FDS = pytest.mark.skipif(not os.path.isdir("/proc/self/fd"), reason="needs /proc/self/fd")


class _Boom:
    """Pickles as a call that raises, so unpickling it fails after the check passed."""

    def __reduce__(self):
        return (_boom, ())


def _boom():
    raise RuntimeError("boom on unpickle")


@POSIX_ONLY
@LINUX_FDS
@pytest.mark.parametrize("scenario", ["refused", "loaded", "missing_model", "load_raises"])
def test_no_descriptor_left_open(tmp_path, scenario):
    root = os.path.realpath(str(tmp_path))
    if scenario == "refused":
        # the last artifact checked is refused, so the other eight are open at that point (F5)
        d = _model_dir(tmp_path, artifact_modes={"failure_prediction_feature_importance.pkl": 0o646})
    elif scenario == "missing_model":
        d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "failure_prediction_model.pkl"])
    else:
        d = _model_dir(tmp_path)
    if scenario == "load_raises":
        import joblib
        joblib.dump(_Boom(), str(d / "health_prediction_model.pkl"))
        _chmod(str(d / "health_prediction_model.pkl"), 0o644)
    assert _open_fds_under(root) == [], "premise: nothing under tmp_path is open before the instance"
    gc.collect()  # collect earlier rows' garbage first, so a ResourceWarning below is this instance's
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        if scenario == "load_raises":
            with pytest.raises(RuntimeError, match="boom on unpickle") as raised:
                ArcPredictor(model_dir=str(d))
            held = raised  # the traceback still references the instance while counting
        else:
            held = ArcPredictor(model_dir=str(d))
        assert _open_fds_under(root) == [], f"{scenario}: descriptors left open"
        if scenario == "refused":
            _assert_refused(held, "failure_prediction_feature_importance.pkl is world-writable")
        elif scenario == "loaded":
            _assert_not_refused(held)
            assert set(held.models) == set(MODEL_TYPES)
        elif scenario == "missing_model":
            assert set(held.model_load_errors) == {"failure_prediction"}
            assert set(held.models) == {"health_prediction", "anomaly_detection"}
        del held
        gc.collect()
    leaked = [w for w in caught if issubclass(w.category, ResourceWarning)]
    assert leaked == [], [str(w.message) for w in leaked]


@POSIX_ONLY
@LINUX_FDS
@pytest.mark.parametrize("which", ["dir", "artifact"])
def test_fstat_error_is_refused_without_leaking(tmp_path, monkeypatch, which):
    # K13 (F11): an fstat failure on the directory (1st fstat) or an artifact (2nd) refuses, and no
    # descriptor stays open.
    d = _model_dir(tmp_path)
    root = os.path.realpath(str(tmp_path))
    nth = 1 if which == "dir" else 2
    real_fstat = os.fstat
    real_check = ArcPredictor._model_dir_trust_problem
    inside = []
    calls = []

    def failing_fstat(fd, *args, **kwargs):
        if inside:
            calls.append(fd)
            if len(calls) == nth:
                raise OSError(errno.EIO, os.strerror(errno.EIO))
        return real_fstat(fd, *args, **kwargs)

    def check(self, artifact_paths):
        inside.append(True)
        try:
            return real_check(self, artifact_paths)
        finally:
            inside.pop()

    monkeypatch.setattr(ArcPredictor, "_model_dir_trust_problem", check)
    monkeypatch.setattr(predictor_module.os, "fstat", failing_fstat)
    gc.collect()  # collect earlier rows' garbage first, so a ResourceWarning below is this instance's
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        p = ArcPredictor(model_dir=str(d))
        assert len(calls) == nth, "premise: the check stopped at the planned fstat failure"
        _assert_refused(p, f"could not be checked: [Errno {errno.EIO}] {os.strerror(errno.EIO)}")
        assert _open_fds_under(root) == []
        # a file object the check opened but did not register would be closed only by the collector,
        # with a ResourceWarning (code review F3)
        del p
        gc.collect()
    leaked = [w for w in caught if issubclass(w.category, ResourceWarning)]
    assert leaked == [], [str(w.message) for w in leaked]


@POSIX_ONLY
def test_model_dir_swapped_between_open_and_check_is_refused(tmp_path, monkeypatch):
    # K1: the opened directory is writable; a trusted one is renamed onto the path right after the
    # open. The check judges the opened directory (fstat), not whatever the path names now.
    d = _model_dir(tmp_path, dir_mode=0o777, tag_prefix="evil-")
    trusted = _model_dir(tmp_path, name="trusted")

    def swap():
        os.rename(str(d), str(tmp_path / "moved"))
        os.rename(str(trusted), str(d))

    seam = _Seam(1, swap)
    _install_seam(monkeypatch, "open", seam)
    p = ArcPredictor(model_dir=str(d))
    assert seam.fired == 1, "premise: the swap ran once, right after the directory open"
    _assert_refused(p, "is group-writable")


@POSIX_ONLY
def test_model_dir_swapped_before_artifact_opens_is_not_unpickled(tmp_path, monkeypatch):
    # K3: a trusted directory is opened, then a writable directory holding trusted-mode artifacts is
    # renamed onto the path. Artifacts are opened relative to the opened directory, so its files load.
    d = _model_dir(tmp_path)
    evil = _model_dir(tmp_path, dir_mode=0o777, name="evil", tag_prefix="evil-")

    def swap():
        os.rename(str(d), str(tmp_path / "moved"))
        os.rename(str(evil), str(d))

    seam = _Seam(1, swap)
    _install_seam(monkeypatch, "open", seam)
    p = ArcPredictor(model_dir=str(d))
    assert seam.fired == 1, "premise: the swap ran once, right after the directory open"
    _assert_all_originals_loaded(p)


@POSIX_ONLY
def test_artifact_swapped_between_open_and_check_is_refused(tmp_path, monkeypatch):
    # K6: the opened artifact is world-writable; a trusted file replaces the path right after its
    # open. The check judges the opened file (fstat), so the directory is refused.
    d = _model_dir(tmp_path, artifact_modes={"health_prediction_model.pkl": 0o646})
    target = str(d / "health_prediction_model.pkl")
    seam = _Seam(2, lambda: _replace(target, lambda tmp: _write_canary(tmp, "replacement")))
    _install_seam(monkeypatch, "open", seam)
    p = ArcPredictor(model_dir=str(d))
    assert seam.fired == 1, "premise: the swap ran once, right after the first artifact open"
    _assert_refused(p, "health_prediction_model.pkl is world-writable")


@POSIX_ONLY
@pytest.mark.skipif(not hasattr(os, "O_PATH"), reason="needs O_PATH to open a directory without read")
def test_search_only_model_dir_loads(tmp_path):
    # K2: a directory the process may search but not list (0o300) loads, as at base.
    _skip_as_root()
    d = _model_dir(tmp_path)
    _chmod(str(d), 0o300)
    try:
        with pytest.raises(PermissionError):
            os.listdir(str(d))
        p = ArcPredictor(model_dir=str(d))
    finally:
        _chmod(str(d), 0o755)
    _assert_not_refused(p)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)


@POSIX_ONLY
@pytest.mark.parametrize("suffix", ["model", "scaler", "feature_importance"])
def test_unreadable_artifact_is_refused_without_raising(tmp_path, suffix):
    # K11 (owner: refuse; base raised for model/scaler and degraded for feature_importance).
    _skip_as_root()
    name = f"anomaly_detection_{suffix}.pkl"
    d = _model_dir(tmp_path, artifact_modes={name: 0o000})
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, f"{name} could not be checked")
    _assert_refused(p, os.strerror(errno.EACCES))


@POSIX_ONLY
def test_unopenable_artifact_under_missing_model_refuses_every_type(tmp_path):
    # The check opens every artifact it reaches, a scaler whose model is missing included, so an
    # unreadable one refuses the directory (code review F2a; by reading, base never opened that
    # scaler and loaded the other two types).
    _skip_as_root()
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "health_prediction_model.pkl"],
                   artifact_modes={"health_prediction_scaler.pkl": 0o000})
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, "health_prediction_scaler.pkl could not be checked")


@POSIX_ONLY
@pytest.mark.parametrize("suffix", ["model", "scaler", "feature_importance"])
def test_artifact_that_is_a_directory_is_refused_without_raising(tmp_path, suffix):
    name = f"anomaly_detection_{suffix}.pkl"
    d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != name])
    (d / name).mkdir()
    p = ArcPredictor(model_dir=str(d))
    _assert_refused(p, f"{name} could not be checked")
    _assert_refused(p, os.strerror(errno.EISDIR))


@POSIX_ONLY
@pytest.mark.parametrize("what", ["artifact", "dir"])
def test_missing_error_names_full_artifact_path(tmp_path, what):
    # K9: a missing file keeps the FileNotFoundError text a load by path gave, naming the full path.
    if what == "artifact":
        d = _model_dir(tmp_path, artifacts=[a for a in ARTIFACTS if a != "failure_prediction_model.pkl"])
        types = ["failure_prediction"]
    else:
        d = tmp_path / "absent"
        types = list(MODEL_TYPES)
    p = ArcPredictor(model_dir=str(d))
    assert set(p.model_load_errors) == set(types)
    for model_type in types:
        expected = f"[Errno 2] No such file or directory: '{d}/{model_type}_model.pkl'"
        assert p.model_load_errors[model_type] == expected


@WINDOWS_ONLY
def test_windows_trusted_dir_loads_without_posix_check(tmp_path):
    d = _model_dir(tmp_path, dir_mode=None)
    p = ArcPredictor(model_dir=str(d))
    _assert_not_refused(p)
    assert sorted(CANARY_HITS) == sorted(a[:-4] for a in ARTIFACTS)
