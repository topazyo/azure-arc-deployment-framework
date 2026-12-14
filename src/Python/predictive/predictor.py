import errno
import math
import os
import stat
import numpy as np
import pandas as pd
import joblib
from typing import Dict, List, Any, Optional
from datetime import datetime
from sklearn.preprocessing import StandardScaler
from ..common.logging_config import get_logger

# Every file load_models unpickles per model type; the trust check covers exactly these.
_ARTIFACT_SUFFIXES = ('model', 'scaler', 'feature_importance')


def _stat_problem(path: str, st: os.stat_result, allowed_owners: set) -> Optional[str]:
    """Why another local user could replace the file at path, or None (AR-63)."""
    if st.st_uid not in allowed_owners:
        return f"{path} is owned by uid {st.st_uid}, not by this process or root"
    if st.st_mode & stat.S_IWGRP:
        return f"{path} is group-writable"
    if st.st_mode & stat.S_IWOTH:
        return f"{path} is world-writable"
    return None


def _missing(path: str) -> FileNotFoundError:
    """The FileNotFoundError a load by path would raise for path (its text names the full path)."""
    return FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), path)


class ArcPredictor:
    """Loads trained models and makes predictions."""

    # PERF-003: Module-level artifact cache — keyed by realpath(model_dir).
    # Avoids repeated joblib.load() calls when ArcPredictor is re-instantiated
    # with the same model directory within the same process.
    _model_cache: Dict[str, Dict[str, Any]] = {}

    # Added config
    def __init__(self, model_dir: str, config: Dict[str, Any] = None):
        """Initializes ArcPredictor, loading models from model_dir."""
        self.model_dir = model_dir
        self.config = config if config else {}  # Store config
        self.models: Dict[str, Any] = {}
        self.scalers: Dict[str, StandardScaler] = {}  # Type hint for clarity
        # Renamed from model_metadata
        self.feature_info: Dict[str, Dict[str, Any]] = {}
        self.model_load_errors: Dict[str, str] = {}
        self.logger = get_logger('ArcPredictor')
        self.load_models()

    def load_models(self):
        """Load all trained models and scalers.

        PR-121: on POSIX the trust check opens the artifacts it checks and keeps the open files in
        _checked_artifacts; the loads read those files. Any file still open at the end (unused after a
        missing model, or after a load raised) is closed here.
        """
        self._checked_artifacts: Dict[str, Any] = {}
        try:
            self._load_models()
        finally:
            self._close_checked_artifacts()

    def _load_models(self):
        model_types = [
            'health_prediction',
            'anomaly_detection',
            'failure_prediction']

        # PERF-003: Check the process-level artifact cache first. AR-98: an entry is used only
        # while the artifacts' fingerprint is unchanged; it is taken before any load, so a file
        # replaced during the loads below is seen by the next instance.
        cache_key = os.path.realpath(self.model_dir)
        fingerprint = self._artifact_fingerprint(model_types)
        cached = ArcPredictor._model_cache.get(cache_key)
        if cached is not None and cached['fingerprint'] == fingerprint:
            self.models = dict(cached['models'])
            self.scalers = dict(cached['scalers'])
            self.feature_info = dict(cached['feature_info'])
            self.model_load_errors = dict(cached['model_load_errors'])
            self.logger.info(
                "ArcPredictor: loaded model artifacts from in-process cache "
                "(skipped disk I/O)."
            )
            return
        if cached is not None:
            self.logger.info(
                "ArcPredictor: model artifacts changed since they were cached; reloading.")

        # AR-63: joblib.load runs pickle, which executes code, so check every artifact
        # path before the first load and refuse the whole directory on any problem.
        refusal = self._model_dir_trust_problem([
            self._artifact_path(model_type, suffix)
            for model_type in model_types
            for suffix in _ARTIFACT_SUFFIXES
        ])
        if refusal is not None:
            self.logger.error(f"Refusing to load model artifacts from {self.model_dir}: {refusal}")

        for model_type in model_types:
            model_path = self._artifact_path(model_type, 'model')
            scaler_path = self._artifact_path(model_type, 'scaler')
            # Path for feature info (assuming ArcModelTrainer saves it this way)
            # Step 7 (ArcModelTrainer) saved 'feature_importance' which was a dict:
            # {'names': [...], 'importances': [...]}
            # This is more aligned with 'feature_info.pkl' than 'metadata.pkl' or
            # 'feature_importance.pkl' alone.
            # Let's assume the file is named more generically like 'feature_info.pkl' or
            # use the existing 'feature_importance.pkl'
            # and derive ordered_features and importances from it.
            # Based on prompt: (
            #   "ArcModelTrainer saves feature_importance as a dictionary where "
            #   "model.feature_importances_ were zipped with an ordered list of feature names."
            # )
            # So, list(loaded_feature_importance.keys()) would give the ordered
            # feature names.

            # Let's assume ArcModelTrainer saves a dict like:
            # {'names': ['feat1', 'feat2'], 'importances': [0.5, 0.5]}
            # OR, if it saved dict(zip(ordered_names, importances)), then keys() gives names.
            # The prompt for Step 7 (ArcModelTrainer) saved:
            # self.feature_importance[model_type] = {
            #   'names': feature_names,
            #   'importances': model.feature_importances_.tolist()
            # }
            # So we load this dict.
            feature_info_path = self._artifact_path(model_type, 'feature_importance')

            # Always initialize feature_info for the type so downstream code
            # can be defensive.
            self.feature_info[model_type] = {}

            if refusal is not None:
                self.model_load_errors[model_type] = (
                    f"Refused to load model artifacts from {self.model_dir}: {refusal}")
                self.feature_info[model_type]['ordered_features'] = []
                self.feature_info[model_type]['importances_map'] = None
                self.feature_info[model_type]['algorithm'] = 'Unknown'
                continue  # refused: nothing is unpickled

            try:
                self.models[model_type] = self._load_artifact(model_path)
                self.scalers[model_type] = self._load_artifact(scaler_path)
            except FileNotFoundError as e:
                self.model_load_errors[model_type] = str(e)
                self.logger.warning(
                    f"Model artifacts not found for {model_type}. "
                    f"Expected: {model_path} and {scaler_path}. "
                    "Predictions for this model_type will return an error until models are trained."
                )
                # Skip feature info loading too; it doesn't help without a
                # model.
                self.feature_info[model_type]['ordered_features'] = []
                self.feature_info[model_type]['importances_map'] = None
                self.feature_info[model_type]['algorithm'] = 'Unknown'
                continue

            try:
                loaded_feature_info = self._load_artifact(feature_info_path)
                if isinstance(loaded_feature_info, dict):
                    self.feature_info[model_type]['ordered_features'] = loaded_feature_info.get(
                        'names', [])
                    raw_importances = loaded_feature_info.get('importances')
                    self.feature_info[model_type]['algorithm'] = loaded_feature_info.get(
                        'algorithm', 'RandomForestClassifier')

                    if raw_importances is not None and self.feature_info[model_type]['ordered_features']:
                        if len(
                                self.feature_info[model_type]
                                ['ordered_features']) == len(raw_importances):
                            self.feature_info[model_type]['importances_map'] = dict(
                                zip(self.feature_info[model_type]['ordered_features'], raw_importances)
                            )
                        else:
                            self.logger.error(
                                f"Mismatch between number of feature names and importances for {model_type}. "
                                "Cannot create importance map."
                            )
                            self.feature_info[model_type]['importances_map'] = None
                    else:
                        self.feature_info[model_type]['importances_map'] = None

                    self.logger.info(
                        f"Loaded feature info for {model_type}. Algorithm: "
                        f"{self.feature_info[model_type]['algorithm']}. Features: "
                        f"{len(self.feature_info[model_type]['ordered_features'])}."
                    )
                else:
                    self.logger.warning(
                        f"Feature info file at {feature_info_path} for {model_type} is not a dictionary. Cannot parse.")
                    self.feature_info[model_type]['ordered_features'] = []
                    self.feature_info[model_type]['importances_map'] = None
                    self.feature_info[model_type]['algorithm'] = 'Unknown'
            except FileNotFoundError:
                self.logger.warning(
                    f"Feature info file not found for {model_type} at {feature_info_path}. "
                    "Feature ordering may be unavailable for this model_type."
                )
                self.feature_info[model_type]['ordered_features'] = []
                self.feature_info[model_type]['importances_map'] = None
                self.feature_info[model_type]['algorithm'] = 'Unknown'
            except Exception as e_fi:
                self.logger.error(
                    f"Error loading feature info for {model_type} from {feature_info_path}: {e_fi}",
                    exc_info=True,
                )
                self.feature_info[model_type]['ordered_features'] = []
                self.feature_info[model_type]['importances_map'] = None
                self.feature_info[model_type]['algorithm'] = 'Unknown'

        self.logger.info("Model load completed.")

        # A refusal is never cached (PR-120): after a refusal, the next instance runs the check
        # again, so a directory fixed in-process, or a change of effective uid, is judged afresh.
        if refusal is not None:
            return

        # PERF-003: Store in cache for future instantiations with same model_dir.
        ArcPredictor._model_cache[cache_key] = {
            'models': dict(self.models),
            'scalers': dict(self.scalers),
            'feature_info': dict(self.feature_info),
            'model_load_errors': dict(self.model_load_errors),
            'fingerprint': fingerprint,
        }

    def _artifact_path(self, model_type: str, suffix: str) -> str:
        """Path of one artifact; the trust check and the loads both build paths here.

        Raises ValueError for a suffix outside _ARTIFACT_SUFFIXES, the files the trust check covers.
        """
        if suffix not in _ARTIFACT_SUFFIXES:
            raise ValueError(f"unknown model artifact suffix {suffix!r}")
        return f"{self.model_dir}/{model_type}_{suffix}.pkl"

    def _artifact_fingerprint(self, model_types: List[str]) -> tuple:
        """Stat key of the model directory and of each artifact load_models reads (AR-98, PR-120).

        Each key is (name, st_mtime_ns, st_size, st_mode, st_uid, st_ctime_ns), the directory's
        under the name '.'. Keyed by file name, not path, so two spellings of one directory share a
        cache entry. st_mode and st_uid make a chmod or chown a cache miss. On POSIX, st_ctime_ns
        catches a same-size rewrite whose mtime was kept or restored (os.utime, cp -p, rsync -t); a
        rewrite inside one timestamp tick moves neither field, and on Windows st_ctime is the
        creation time. A path that cannot be stat'ed (missing included)
        gets (name, None, <error type>) instead of raising; the trust check and the loads then
        behave as on a cold load.
        """
        paths = [('.', self.model_dir)]
        for model_type in model_types:
            for suffix in _ARTIFACT_SUFFIXES:
                paths.append((f"{model_type}_{suffix}.pkl", self._artifact_path(model_type, suffix)))
        entries = []
        for name, path in paths:
            try:
                st = os.stat(path)
            except OSError as e:
                entries.append((name, None, type(e).__name__))
                continue
            entries.append((name, st.st_mtime_ns, st.st_size, st.st_mode, st.st_uid, st.st_ctime_ns))
        return tuple(entries)

    def _model_dir_trust_problem(self, artifact_paths: List[str]) -> Optional[str]:
        """Why the model directory must not be unpickled from, or None (AR-63).

        Refuses, on POSIX, a directory or artifact that is group- or world-writable or owned
        by a uid other than the one this process acts as (os.geteuid) or root, and an
        artifact that is a symlink. PR-121: the directory is opened once (O_DIRECTORY, and
        O_PATH where the OS has it, so a directory the process may search but not list still
        opens) and each artifact is opened by name relative to that descriptor with
        O_NOFOLLOW. Mode and owner come from os.fstat of the open descriptors, and the open
        artifact files are kept in _checked_artifacts for the loads, so the bytes checked are
        the bytes unpickled. A missing directory or artifact is not a refusal: it is recorded
        as a FileNotFoundError naming the artifact path, which the per-type load raises. Any
        other OSError from the opens or fstat calls (PermissionError, IsADirectoryError,
        NotADirectoryError) is a refusal, so it does not raise out of __init__ (PR-120). The
        files the check opened, on a refusal included, are closed by load_models.

        Not applied on Windows, where these mode bits carry no ACL meaning: the PowerShell
        wrappers check the directory ACL (PR-66), and a direct CLI call on Windows has no
        check (AD-8); the loads there open each path themselves.
        """
        if os.name != 'posix':
            return None
        allowed_owners = {os.geteuid(), 0}
        real_dir = os.path.realpath(self.model_dir)  # names the directory in messages only
        dir_flags = os.O_DIRECTORY | getattr(os, 'O_PATH', os.O_RDONLY) | os.O_CLOEXEC
        try:
            dir_fd = os.open(self.model_dir, dir_flags)
        except FileNotFoundError:
            for path in artifact_paths:
                self._checked_artifacts[path] = _missing(path)
            return None  # missing directory: the per-type load reports it
        except OSError as e:
            return f"{real_dir} could not be checked: {e}"
        try:
            return self._open_checked_artifacts(dir_fd, real_dir, artifact_paths, allowed_owners)
        finally:
            os.close(dir_fd)

    def _open_checked_artifacts(self, dir_fd: int, real_dir: str, artifact_paths: List[str],
                                allowed_owners: set) -> Optional[str]:
        """Check the open directory, then open and check each artifact in it (PR-121)."""
        try:
            problem = _stat_problem(real_dir, os.fstat(dir_fd), allowed_owners)
        except OSError as e:
            return f"{real_dir} could not be checked: {e}"
        if problem is not None:
            return problem
        for path in artifact_paths:
            name = os.path.basename(path)
            try:
                f = open(path, 'rb',
                         opener=lambda _path, flags, _name=name: os.open(
                             _name, flags | os.O_NOFOLLOW, dir_fd=dir_fd))
            except FileNotFoundError:
                self._checked_artifacts[path] = _missing(path)
                continue  # missing artifact: the per-type load reports it
            except OSError as e:
                if e.errno == errno.ELOOP:
                    return f"{path} is a symlink; model artifacts are not opened through links"
                return f"{path} could not be checked: {e}"
            self._checked_artifacts[path] = f
            try:
                problem = _stat_problem(path, os.fstat(f.fileno()), allowed_owners)
            except OSError as e:
                return f"{path} could not be checked: {e}"
            if problem is not None:
                return problem
        return None

    def _load_artifact(self, path: str) -> Any:
        """Unpickle one artifact; on POSIX, the file the trust check opened and checked (PR-121).

        Never reopens the path on POSIX: a FileNotFoundError recorded by the check is raised, and a
        path the check did not open raises KeyError.
        """
        if os.name != 'posix':
            return joblib.load(path)  # no check on Windows (AD-8): loads by path as before
        entry = self._checked_artifacts.pop(path)
        if isinstance(entry, FileNotFoundError):
            raise entry
        with entry as f:
            return joblib.load(f)

    def _close_checked_artifacts(self) -> None:
        """Close every file the trust check opened that no load consumed (PR-121)."""
        for entry in self._checked_artifacts.values():
            if not isinstance(entry, FileNotFoundError):
                entry.close()
        self._checked_artifacts.clear()

    def _ensure_model_loaded(
            self, model_type: str) -> Optional[Dict[str, Any]]:
        if model_type not in self.models or model_type not in self.scalers:
            return {
                "error": "ModelNotLoaded",
                "model_type": model_type,
                "message": "Model/scaler artifacts are not loaded for this model_type.",
                "details": self.model_load_errors.get(model_type),
                "timestamp": datetime.now().isoformat(),
            }
        return None

    def predict_health(self, telemetry_data: Dict[str, Any]) -> Dict[str, Any]:
        """Predict health status based on telemetry data."""
        model_type = 'health_prediction'
        try:
            not_loaded = self._ensure_model_loaded(model_type)
            if not_loaded is not None:
                return not_loaded

            raw_features_array = self.prepare_features(
                telemetry_data, model_type)
            if raw_features_array is None or raw_features_array.size == 0:
                self.logger.error(
                    f"Feature preparation failed or resulted in empty array for {model_type}.")
                return {
                    "error": f"Feature preparation failed or resulted in empty data for {model_type}."}

            scaled_features_array = self.scalers[model_type].transform(
                raw_features_array)
            prediction = self.models[model_type].predict_proba(
                scaled_features_array)[0]
            # Use feature_info for impacts
            current_feature_info = self.feature_info.get(model_type, {})
            importances_map = current_feature_info.get('importances_map')
            ordered_feature_names = current_feature_info.get(
                'ordered_features', [])

            feature_impacts = {}
            if importances_map and ordered_feature_names:
                # calculate_feature_impacts expects the 1D scaled feature array
                feature_impacts = self.calculate_feature_impacts(
                    scaled_features_array[0],
                    importances_map,  # This is the dict of name:importance
                    ordered_feature_names  # This is the ordered list
                )
            else:
                self.logger.warning(
                    f"Feature importance map or ordered names not "
                    f"available for {model_type}. Skipping impact "
                    f"calculation."
                )

            return {
                'prediction': {
                    'healthy_probability': prediction[1],
                    'unhealthy_probability': prediction[0]
                },
                'feature_impacts': feature_impacts,
                'timestamp': datetime.now().isoformat()
            }

        except Exception as e:
            self.logger.error(f"Health prediction failed: {str(e)}")
            raise

    def detect_anomalies(
            self, telemetry_data: Dict[str, Any]) -> Dict[str, Any]:
        """Detect anomalies in telemetry data."""
        model_type = 'anomaly_detection'
        try:
            not_loaded = self._ensure_model_loaded(model_type)
            if not_loaded is not None:
                return not_loaded

            raw_features_array = self.prepare_features(
                telemetry_data, model_type)
            if raw_features_array is None or raw_features_array.size == 0:
                self.logger.error(
                    f"Feature preparation failed or resulted in empty array for {model_type}.")
                return {
                    "error": f"Feature preparation failed or resulted in empty data for {model_type}."}

            scaled_features_array = self.scalers[model_type].transform(
                raw_features_array)
            anomaly_scores = self.models[model_type].score_samples(
                scaled_features_array)
            is_anomaly_prediction = self.models[model_type].predict(scaled_features_array)[
                0]

            # No feature impacts typically for IsolationForest from
            # .feature_importances_

            return {
                'is_anomaly': bool(is_anomaly_prediction == -1),
                # score_samples returns the negative of the anomaly score.
                # Higher is more normal.
                'anomaly_score': float(anomaly_scores[0]),
                # For consistency, one might invert this or use decision_function.
                # Let's assume this score is directly usable/interpretable as is for now.
                # 'threshold': self.models[model_type].threshold_,
                # threshold_ is for contamination if using it to predict.
                # The score itself is more of a relative measure.
                'timestamp': datetime.now().isoformat()
            }

        except Exception as e:
            self.logger.error(f"Anomaly detection failed: {str(e)}")
            raise

    def predict_failures(
            self, telemetry_data: Dict[str, Any]) -> Dict[str, Any]:
        """Predict potential failures based on telemetry data."""
        model_type = 'failure_prediction'
        try:
            not_loaded = self._ensure_model_loaded(model_type)
            if not_loaded is not None:
                return not_loaded

            raw_features_array = self.prepare_features(
                telemetry_data, model_type)
            if raw_features_array is None or raw_features_array.size == 0:
                self.logger.error(
                    f"Feature preparation failed or resulted in empty array for {model_type}.")
                return {
                    "error": f"Feature preparation failed or resulted in empty data for {model_type}."}

            scaled_features_array = self.scalers[model_type].transform(
                raw_features_array)
            prediction = self.models[model_type].predict_proba(
                scaled_features_array)[0]

            current_feature_info = self.feature_info.get(model_type, {})
            importances_map = current_feature_info.get('importances_map')
            ordered_feature_names = current_feature_info.get(
                'ordered_features', [])

            feature_impacts = {}
            if importances_map and ordered_feature_names:
                feature_impacts = self.calculate_feature_impacts(
                    scaled_features_array[0],
                    importances_map,
                    ordered_feature_names
                )
            else:
                self.logger.warning(
                    f"Feature importance map or ordered names not "
                    f"available for {model_type}. Skipping impact "
                    f"calculation."
                )

            return {
                'prediction': {
                    'failure_probability': prediction[1],
                    'normal_probability': prediction[0]
                },
                'feature_impacts': feature_impacts,
                'risk_level': self.calculate_risk_level(prediction[1]),
                'timestamp': datetime.now().isoformat()
            }

        except Exception as e:
            self.logger.error(f"Failure prediction failed: {str(e)}")
            raise

    def prepare_features(self,
                         telemetry_data: Dict[str,
                                              Any],
                         model_type: str) -> Optional[np.ndarray]:
        """Prepare features for prediction based on the loaded model's required feature order."""
        try:
            if model_type not in self.feature_info or not self.feature_info[model_type].get(
                    'ordered_features'):
                self.logger.error(
                    f"Ordered feature list not loaded for model_type: '{model_type}'. Cannot prepare features.")
                return None

            ordered_feature_names = self.feature_info[model_type][
                'ordered_features']
            if not ordered_feature_names:  # Should be caught by above, but defensive check
                self.logger.error(
                    f"Feature list for model_type: '{model_type}' is empty. Cannot prepare features.")
                return None

            feature_values = []
            for feature_name in ordered_feature_names:
                if feature_name not in telemetry_data:
                    self.logger.warning(
                        f"Feature '{feature_name}' (required by model '{model_type}') not found in telemetry_data. "
                        f"Using 0.0 as default."
                    )
                    feature_values.append(0.0)
                else:
                    value = telemetry_data[feature_name]
                    if pd.isna(value):  # Handle if data source itself has NaN for a feature
                        self.logger.warning(
                            f"Feature '{feature_name}' has NaN value in telemetry_data for '{model_type}'. "
                            f"Using 0.0 as default."
                        )
                        feature_values.append(0.0)
                    else:
                        try:
                            numeric_value = float(value)
                        except ValueError:
                            self.logger.warning(
                                f"Could not convert feature '{feature_name}' value '{value}' to float. Using 0.0.")
                            feature_values.append(0.0)
                            continue
                        # AR-106: 'nan', 'inf' and overflowing strings convert without error.
                        if not math.isfinite(numeric_value):
                            self.logger.warning(
                                f"Feature '{feature_name}' value '{value}' is not finite for '{model_type}'. "
                                f"Using 0.0 as default."
                            )
                            numeric_value = 0.0
                        feature_values.append(numeric_value)

            # Convert to numpy array and reshape for a single sample
            features_array = np.array([feature_values], dtype=float)
            return features_array

        except Exception as e:
            self.logger.error(
                f"Feature preparation failed for {model_type}: {str(e)}", exc_info=True)
            return None

    def calculate_feature_impacts(self,
                                  scaled_features_array_1d: np.ndarray,
                                  # This is the map of name:importance
                                  feature_importance_dict: Dict[str, float],
                                  ordered_feature_names: List[str]
                                  ) -> Dict[str, float]:
        """Calculate the impact of each feature on the prediction using a definitive feature order."""
        impacts = {}
        if not feature_importance_dict:  # Check if the map itself is None or empty
            self.logger.info(
                "Feature importance map is empty or None. Skipping impact calculation.")
            return impacts
        if not ordered_feature_names:
            self.logger.info(
                "Ordered feature names list is empty. Skipping impact calculation.")
            return impacts

        # Ensure consistency between the length of the feature vector and the
        # ordered names list
        if len(scaled_features_array_1d) != len(ordered_feature_names):
            self.logger.error(
                f"Mismatch in length between scaled_features_array_1d ({len(scaled_features_array_1d)}) "
                f"and ordered_feature_names ({len(ordered_feature_names)}). Cannot calculate impacts."
            )
            return impacts

        for i, feature_name in enumerate(ordered_feature_names):
            if feature_name not in feature_importance_dict:
                self.logger.warning(
                    f"Feature '{feature_name}' from ordered list not found in importance map. Skipping its impact.")
                continue  # Skip if importance for this specific feature is not available

            importance = feature_importance_dict[feature_name]
            feature_value = scaled_features_array_1d[i]
            impacts[feature_name] = float(feature_value * importance)

        # Check against the numpy array shape
        if len(ordered_feature_names) != scaled_features_array_1d.shape[0]:
            self.logger.warning(
                f"Mismatch in length between ordered feature names ({len(ordered_feature_names)}) "
                f"and prepared scaled features array ({scaled_features_array_1d.shape[0]}). "
                "Impact calculation might be incomplete or incorrect."
            )
        return impacts

    def calculate_risk_level(self, failure_probability: float) -> str:
        """Calculates risk level string from failure probability."""  # Generic
        if failure_probability >= 0.75:
            return 'Critical'
        elif failure_probability >= 0.5:
            return 'High'
        elif failure_probability >= 0.25:
            return 'Medium'
        else:
            return 'Low'
