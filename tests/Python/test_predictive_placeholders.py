import pytest
import pandas as pd
import numpy as np
from typing import Dict, Any, List
import joblib
import os
from unittest.mock import patch, MagicMock

# Add src to path to allow direct import of modules
import sys
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src')))

from Python.predictive.ArcRemediationLearner import ArcRemediationLearner
from Python.predictive.feature_engineering import FeatureEngineer
from Python.predictive.model_trainer import ArcModelTrainer
from Python.predictive.predictive_analytics_engine import PredictiveAnalyticsEngine
from Python.predictive.predictor import ArcPredictor
from Python.analysis.pattern_analyzer import PatternAnalyzer # For PredictiveAnalyticsEngine dependency

@pytest.fixture
def base_predictive_config() -> Dict[str, Any]:
    # From src/config/ai_config.json structure
    return {
        "feature_engineering": {
            "lags": [1, 2],      # Smaller for test data
        },
        "model_config": {
            "features": {
                "health_prediction": {
                    "required_features": ["cpu_usage", "memory_usage", "disk_usage", "network_latency", "error_count", "warning_count"],
                    "missing_strategy": "mean",
                    "target_column": "is_healthy"
                },
                "anomaly_detection": {
                    "required_features": ["cpu_usage", "memory_usage", "disk_usage", "network_latency", "request_count", "response_time"],
                    "missing_strategy": "median"
                },
                "failure_prediction": {
                    "required_features": ["service_restarts", "error_count", "cpu_spikes", "memory_spikes", "connection_drops"],
                    "missing_strategy": "zero",
                    "target_column": "will_fail"
                }
            },
            "models": {
                "health_prediction": {"n_estimators": 10, "max_depth": 3}, # Faster training
                "anomaly_detection": {"contamination": 0.05},
                "failure_prediction": {"n_estimators": 10, "max_depth": 3} # Faster training
            }
        },
    }

@pytest.fixture
def sample_remediation_data() -> Dict[str, Any]:
    return {
        "error_type": "NetworkFailure",
        "action": "RestartNetworking",
        "outcome": "success",
        "context": {
            "cpu_usage": 0.5, "memory_usage": 0.6, "error_count": 5,
            "service_status": 1, "connection_status": 0
        }
    }

@pytest.fixture
def sample_feature_data_df() -> pd.DataFrame:
    # Increased samples and ensured balance for target variables
    data = {
        'timestamp': pd.to_datetime([
            '2023-01-01 10:00:00', '2023-01-01 10:05:00', '2023-01-01 10:10:00', '2023-01-01 10:15:00',
            '2023-01-01 10:20:00', '2023-01-01 10:25:00', '2023-01-01 10:30:00', '2023-01-01 10:35:00'
        ]),
        'cpu_usage': [0.5, 0.6, 0.55, 0.8, 0.2, 0.3, 0.9, 0.1],
        'memory_usage': [0.7, 0.72, 0.71, 0.75, 0.5, 0.6, 0.8, 0.4],
        'disk_usage': [0.4, 0.41, 0.42, 0.39, 0.2, 0.25, 0.5, 0.15],
        'network_latency': [50, 55, 52, 60, 30, 35, 70, 25],
        'error_count': [1, 0, 1, 3, 0, 0, 4, 1],
        'warning_count': [2,1,0, 2, 1, 0, 3, 0],
        'request_count': [100,110,105, 120, 90, 95, 130, 85],
        'response_time': [120,130,125, 140, 100, 110, 150, 90],
        'service_restarts': [0,0,1,0, 0, 0, 1, 0],
        'cpu_spikes': [0,1,0,2, 0, 1, 1, 0],
        'memory_spikes': [1,0,0,1, 1, 0, 1, 0],
        'connection_drops': [0,0,0,1, 0, 0, 1, 0],
        'is_healthy': [1,1,0,0, 1,1,0,0],
        'will_fail': [0,0,1,1, 0,0,1,1]
    }
    return pd.DataFrame(data)


class TestArcRemediationLearner:
    def test_arl_learn_from_remediation(self, base_predictive_config, sample_remediation_data):
        arl = ArcRemediationLearner(config=base_predictive_config.get('remediation_learner_config', {}))
        arl.model = MagicMock() # Mock the model attribute
        arl.model.fit.return_value = None # Ensure fit() can be called
        # Mock trainer and predictor for this test
        arl.trainer = MagicMock()
        arl.predictor = MagicMock()

        # Initial fit requires more than one class if using default RF for predict_proba to work.
        # Forcing a simple case for placeholder, ensuring two classes [0, 1] are seen by fit.
        # The features array must be 2D.
        dummy_features = np.array([[0,0,0,0,0], [1,1,1,1,1]])
        dummy_labels = np.array([0,1])
        arl.model.fit(dummy_features, dummy_labels) # Pre-fit with dummy data

        arl.learn_from_remediation(sample_remediation_data)
        pattern_key_to_check = (sample_remediation_data['error_type'], sample_remediation_data['action'])
        assert pattern_key_to_check in arl.success_patterns
        if arl.trainer: # if trainer was initialized
            arl.trainer.update_models_with_remediation.assert_called_once()


    def test_arl_get_recommendation(self, base_predictive_config, sample_remediation_data):
        arl = ArcRemediationLearner(config=base_predictive_config.get('remediation_learner_config', {}))
        arl.model = MagicMock() # Mock the model attribute
        arl.model.fit.return_value = None # Ensure fit() can be called
        # If get_recommendation uses predictor, that might need mocking too if not already done by test setup
        arl.predictor = MagicMock()
        # Example: Make predictor return a non-None value that can be processed
        arl.predictor.predict_failures.return_value = {"prediction": {"failure_probability": 0.2}}


         # Pre-fit with dummy data representing two classes for predict_proba
        arl.model.fit(np.array([[0,0,0,0,0],[1,1,1,1,1]]), [0,1])
        recommendation = arl.get_recommendation(sample_remediation_data['context'])
        assert "recommended_action" in recommendation
        assert "confidence_score" in recommendation


class TestFeatureEngineer:
    def test_fe_init(self, base_predictive_config):
        fe_cfg = base_predictive_config['feature_engineering']
        fe = FeatureEngineer(config=fe_cfg)
        assert fe.config is fe_cfg
        assert fe.lags == [1, 2]  # from config; the default is [1, 3, 5]

    def test_fe_engineer_features(self, base_predictive_config, sample_feature_data_df):
        fe = FeatureEngineer(config=base_predictive_config['feature_engineering'])
        # Fill NaNs that will be created by rolling/lag before passing to engineer_features
        # as the method itself also fills them, but target might be affected if used directly
        df_copy = sample_feature_data_df.fillna(0).copy() # use .copy()
        features, metadata = fe.engineer_features(
            df_copy, target='is_healthy', exclude_columns=['will_fail'])
        assert isinstance(features, pd.DataFrame)
        assert not features.isnull().values.any()
        assert [name for name in features.columns if 'will_fail' in name] == []
        assert "feature_count" in metadata

class TestArcModelTrainer:
    def test_amt_init(self, base_predictive_config):
        cfg = base_predictive_config['model_config']
        trainer = ArcModelTrainer(config=cfg)
        assert trainer.config is cfg
        assert trainer.models == {}
        assert trainer.scalers == {}
        assert trainer.feature_importance == {}
        assert trainer.remediation_buffer == {}

    def test_amt_train_all_models(self, base_predictive_config, sample_feature_data_df, tmp_path):
        trainer = ArcModelTrainer(config=base_predictive_config['model_config'])

        # For anomaly detection, target is not used, but other models need it
        # Ensure data is clean for training
        df_clean = sample_feature_data_df.fillna(0).copy() # use .copy()

        trainer.train_health_prediction_model(df_clean.copy())
        assert "health_prediction" in trainer.models

        trainer.train_anomaly_detection_model(df_clean.copy())
        assert "anomaly_detection" in trainer.models

        trainer.train_failure_prediction_model(df_clean.copy())
        assert "failure_prediction" in trainer.models

        trainer.save_models(str(tmp_path))
        assert os.path.exists(tmp_path / "health_prediction_model.pkl")
        assert os.path.exists(tmp_path / "anomaly_detection_model.pkl")
        assert os.path.exists(tmp_path / "failure_prediction_model.pkl")

    def test_amt_update_remediation(self, base_predictive_config, sample_remediation_data):
        trainer = ArcModelTrainer(config=base_predictive_config['model_config'])
        response = trainer.update_models_with_remediation(sample_remediation_data)
        # No model_type in the payload and no batch size in config: the defaults apply
        assert response == {
            "status": "queued",
            "reason": "models require offline retrain; sample buffered",
            "queued_count": 1,
            "threshold": 10,
            "model_type": "failure_prediction",
        }
        (sample,) = trainer.remediation_buffer["failure_prediction"]
        # Numeric context values are buffered as floats (the fixture's ints too)
        assert sample["features"] == {
            "cpu_usage": 0.5, "memory_usage": 0.6, "error_count": 5.0,
            "service_status": 1.0, "connection_status": 0.0,
        }
        assert all(type(v) is float for v in sample["features"].values())
        assert sample["target"] is None


@pytest.fixture
def trained_models_path(base_predictive_config, sample_feature_data_df, tmp_path) -> str:
    trainer = ArcModelTrainer(config=base_predictive_config['model_config'])
    df_clean = sample_feature_data_df.fillna(0).copy() # use .copy()
    trainer.train_health_prediction_model(df_clean.copy())
    trainer.train_anomaly_detection_model(df_clean.copy())
    trainer.train_failure_prediction_model(df_clean.copy())
    trainer.save_models(str(tmp_path))
    return str(tmp_path)

class TestArcPredictor:
    def test_ap_init_and_load(self, trained_models_path):
        predictor = ArcPredictor(model_dir=trained_models_path)
        assert predictor is not None
        assert "health_prediction" in predictor.models
        assert "anomaly_detection" in predictor.models
        assert "failure_prediction" in predictor.models

    def test_ap_all_predictions(self, trained_models_path, sample_feature_data_df):
        predictor = ArcPredictor(model_dir=trained_models_path)
        # Use first row of sample data, convert to dict for telemetry_data input
        telemetry_sample = sample_feature_data_df.iloc[0].fillna(0).to_dict() # fillna for safety

        health_pred = predictor.predict_health(telemetry_sample)
        assert "prediction" in health_pred
        assert "healthy_probability" in health_pred["prediction"]

        anomaly_pred = predictor.detect_anomalies(telemetry_sample)
        assert "is_anomaly" in anomaly_pred
        assert "anomaly_score" in anomaly_pred

        failure_pred = predictor.predict_failures(telemetry_sample)
        assert "prediction" in failure_pred
        assert "failure_probability" in failure_pred["prediction"]

class TestPredictiveAnalyticsEngine:
    def test_pae_init(self, base_predictive_config, trained_models_path):
        # Mock PatternAnalyzer to avoid its complex dependencies for this test
        with patch('Python.predictive.predictive_analytics_engine.PatternAnalyzer') as MockPatternAnalyzer:
            mock_pa_instance = MockPatternAnalyzer.return_value
            mock_pa_instance.analyze_patterns.return_value = { # Ensure it returns a dict
                "temporal": {"daily": {"recommendations": []}}, # Adjusted to match actual structure
                "failure": {"recommendations": []},
                "performance": {"recommendations": []},
                "behavioral": {} # Added for completeness
            }

            pa_cfg = {"dbscan_eps": 0.4}
            config = dict(base_predictive_config, pattern_analyzer_config=pa_cfg)
            pae = PredictiveAnalyticsEngine(config=config, model_dir=trained_models_path)
            assert pae.trainer.config is base_predictive_config['model_config']
            assert pae.predictor.model_dir == trained_models_path
            assert pae.pattern_analyzer is mock_pa_instance
            MockPatternAnalyzer.assert_called_once()
            assert MockPatternAnalyzer.call_args.kwargs["config"] is pa_cfg

    def test_pae_analyze_deployment_risk(self, base_predictive_config, trained_models_path, sample_feature_data_df):
        with patch('Python.predictive.predictive_analytics_engine.PatternAnalyzer') as MockPatternAnalyzer:
            mock_pa_instance = MockPatternAnalyzer.return_value
            # Define a more structured return for analyze_patterns mock
            mock_pa_instance.analyze_patterns.return_value = {
                'temporal': {'daily': {'data': 'mock_temporal_daily', 'recommendations': [{'action': 'Test Rec Daily', 'priority': 0.5}]}},
                'behavioral': {'data': 'mock_behavioral', 'recommendations': []},
                'failure': {'data': 'mock_failure', 'recommendations': []},
                'performance': {'data': 'mock_performance', 'recommendations': []}
            }

            pae = PredictiveAnalyticsEngine(config=base_predictive_config, model_dir=trained_models_path)
            server_data_sample = sample_feature_data_df.iloc[0].fillna(0).to_dict() # fillna for safety
            risk_analysis = pae.analyze_deployment_risk(server_data_sample)

            assert "overall_risk" in risk_analysis
            assert "score" in risk_analysis["overall_risk"]
            assert "recommendations" in risk_analysis
            # The mocked daily rec (no details given -> ""); the trained models add none for this row.
            assert risk_analysis["recommendations"] == [
                {"category": "Pattern", "action": "Test Rec Daily", "priority": 0.5, "details": ""}
            ]
