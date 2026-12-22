import pytest
import pandas as pd
import numpy as np
from typing import Dict, Any

# Add src to path to allow direct import of modules
import sys
import os
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src')))

from Python.analysis.RootCauseAnalyzer import RootCauseAnalyzer, SimpleRCAEstimator, SimpleRCAExplainer
from Python.analysis.pattern_analyzer import PatternAnalyzer
from Python.analysis.telemetry_processor import TelemetryProcessor

@pytest.fixture
def base_config() -> Dict[str, Any]:
    # Basic config for testing, parts of this would come from ai_config.json
    return {
        # Add other necessary minimal config if methods directly use it
    }

@pytest.fixture
def sample_incident_data() -> Dict[str, Any]:
    return {
        "cpu_usage": 0.8,
        "memory_usage": 0.9,
        "error_rate": 0.1,
        "response_time": 500,
        # Add other fields if your placeholder methods use them
    }

@pytest.fixture
def sample_telemetry_df() -> pd.DataFrame:
    data = {
        'timestamp': pd.to_datetime(['2023-01-01 10:00:00', '2023-01-01 10:05:00', '2023-01-01 10:10:00']),
        'cpu_usage': [0.5, 0.6, 0.55],
        'memory_usage': [0.7, 0.72, 0.71],
        'error_count': [1, 0, 1],
        'network_latency': [50, 55, 52],
        'request_count': [100, 110, 105],
        'response_time': [120, 130, 125],
    }
    return pd.DataFrame(data)

class TestRootCauseAnalyzer:
    def test_rca_init(self):
        # Non-empty sub-configs: the estimator and explainer replace a falsy config with {}.
        pa_cfg = {"dbscan_eps": 0.3}
        est_cfg = {"marker": "estimator"}
        expl_cfg = {"marker": "explainer"}
        rca = RootCauseAnalyzer(config={
            "pattern_analyzer_config": pa_cfg,
            "rca_estimator_config": est_cfg,
            "rca_explainer_config": expl_cfg,
        })
        assert isinstance(rca.ml_model, SimpleRCAEstimator)
        assert rca.ml_model.config is est_cfg
        assert isinstance(rca.explainer, SimpleRCAExplainer)
        assert rca.explainer.config is expl_cfg
        assert isinstance(rca.pattern_analyzer, PatternAnalyzer)
        assert rca.pattern_analyzer.config is pa_cfg
        assert rca.pattern_analyzer.dbscan_eps == 0.3

    def test_rca_analyze_incident(self, base_config, sample_incident_data):
        rca = RootCauseAnalyzer(config=base_config)
        # Mocking the pattern_analyzer part within RootCauseAnalyzer for this unit test
        # to avoid dependency on PatternAnalyzer's full behavior here.
        class MockPatternAnalyzer:
            def analyze_patterns(self, df):
                return {
                    'temporal': {'recommendations': []},
                    'behavioral': {},
                    'failure': {'recommendations': []},
                    'performance': {'recommendations': []}
                }
        rca.pattern_analyzer = MockPatternAnalyzer()
        analysis_result = rca.analyze_incident(sample_incident_data)
        assert "primary_cause" in analysis_result
        assert "recommendations" in analysis_result
        # No default rule matches this incident, so the one recommendation comes from the fallback cause.
        assert analysis_result["recommendations"] == [{
            "action": "Requires further detailed investigation. Review logs and full telemetry.",
            "priority_score": pytest.approx(0.15),  # impact 0.5 * confidence 0.3
            "source": "RootCauseEstimator",
            "details": "Related to cause: Unknown/Complex Issue. "
                       "Trigger: No specific rule matched the incident data.",
        }]

class TestPatternAnalyzer:
    def test_pa_init(self, base_config):
        # base_config has no dbscan_* keys, so the documented defaults apply.
        assert "dbscan_eps" not in base_config and "dbscan_min_samples" not in base_config
        pa = PatternAnalyzer(config=base_config)
        assert pa.config is base_config
        assert (pa.dbscan_eps, pa.dbscan_min_samples) == (0.5, 5)

    def test_pa_analyze_patterns(self, base_config, sample_telemetry_df):
        pa = PatternAnalyzer(config=base_config)
        patterns = pa.analyze_patterns(sample_telemetry_df)
        assert "temporal" in patterns
        assert "behavioral" in patterns # This might be empty if sample_telemetry_df doesn't have expected cols for DBSCAN
        assert "failure" in patterns
        assert "performance" in patterns
        # Check for recommendations key in sub-patterns
        assert "recommendations" in patterns.get("temporal", {}).get("daily", {}) # Placeholder returns recommendations inside daily, weekly etc.
        assert "recommendations" in patterns.get("failure", {})
        assert "recommendations" in patterns.get("performance", {})


    def test_pa_individual_pattern_methods(self, base_config, sample_telemetry_df):
        pa = PatternAnalyzer(config=base_config)
        assert isinstance(pa.analyze_daily_patterns(sample_telemetry_df), dict)
        assert isinstance(pa.analyze_weekly_patterns(sample_telemetry_df), dict)
        assert isinstance(pa.analyze_monthly_patterns(sample_telemetry_df), dict)
        # Current implementation returns structured dicts for these helpers
        common_causes = pa.identify_common_failure_causes(sample_telemetry_df)
        assert isinstance(common_causes, dict)
        assert 'common_causes' in common_causes

        precursors = pa.identify_failure_precursors(sample_telemetry_df)
        assert isinstance(precursors, dict)
        assert 'precursors' in precursors

        assert isinstance(pa.analyze_failure_impact(sample_telemetry_df), dict)
        assert isinstance(pa.analyze_resource_usage_patterns(sample_telemetry_df), dict)

        bottlenecks = pa.identify_bottlenecks(sample_telemetry_df)
        assert isinstance(bottlenecks, dict)
        assert 'detected_bottlenecks' in bottlenecks

        assert isinstance(pa.analyze_performance_trends(sample_telemetry_df), dict)

class TestTelemetryProcessor:
    def test_tp_init(self, base_config):
        tp = TelemetryProcessor(config=base_config)
        assert tp.config is base_config
        assert tp.pca.n_components == 0.95  # keep 95% of the variance

    def test_tp_process_telemetry(self, base_config, sample_telemetry_df):
        tp = TelemetryProcessor(config=base_config)
        # Convert DataFrame to list of dicts for process_telemetry input
        telemetry_list_of_dicts = sample_telemetry_df.to_dict(orient='records')
        processed_data = tp.process_telemetry(telemetry_list_of_dicts)
        assert "processed_data" in processed_data
        assert "anomalies" in processed_data
        assert "trends" in processed_data
        assert "insights" in processed_data

    def test_tp_handle_missing_values(self, base_config):
        tp = TelemetryProcessor(config=base_config)
        data_with_nans = pd.DataFrame({'A': [1, np.nan, 3], 'B': [np.nan, 'x', 'y']})
        df_processed = tp._handle_missing_values(data_with_nans.copy())
        assert not df_processed.isnull().values.any()

    def test_tp_prepare_feature_matrix(self, base_config):
        tp = TelemetryProcessor(config=base_config)
        # Sample features dict structure based on _extract_features
        features_dict = {
            'cpu': {'average': 60, 'max': 80, 'trend': {'slope': 0.1, 'r_squared': 0.5}},
            'memory': {'average': 70, 'max': 85, 'trend': {'slope': -0.05, 'r_squared': 0.4}},
            'errors': {'total': 5, 'trend': {'slope': 0.01, 'r_squared': 0.2}}
        }
        matrix = tp._prepare_feature_matrix(features_dict)
        assert isinstance(matrix, np.ndarray)
        # Based on current placeholder: [cpu_avg, memory_avg, error_total]
        assert matrix.shape == (1, 3)
        assert matrix[0,0] == 60
        assert matrix[0,1] == 70
        assert matrix[0,2] == 5


    def test_tp_calculate_derived_features(self, base_config, sample_telemetry_df):
        tp = TelemetryProcessor(config=base_config)
        derived = tp._calculate_derived_features(sample_telemetry_df.copy()) # Pass a copy to avoid modifying fixture
        assert "error_rate" in derived
        assert "resource_utilization_ratio" in derived
