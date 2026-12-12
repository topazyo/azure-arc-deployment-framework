from typing import Dict, List, Any, Optional
import numpy as np
import pandas as pd
from .model_trainer import ArcModelTrainer
from .predictor import ArcPredictor
from .ArcRemediationLearner import ArcRemediationLearner
from ..analysis.pattern_analyzer import PatternAnalyzer
from ..common.logging_config import get_logger


# The predictors each --analysistype value runs (AR-25), in the order the engine calls and checks them.
ANALYSIS_TYPE_PREDICTORS = {
    'Full': ('health_prediction', 'failure_prediction', 'anomaly_detection'),
    'Health': ('health_prediction',),
    'Failure': ('failure_prediction',),
    'Anomaly': ('anomaly_detection',),
}


class ModelPredictionError(Exception):
    """A predictor returned an error dict instead of a prediction (AR-44)."""

    def __init__(self, model_type: str, predictor_error: str):
        super().__init__(
            f"Model '{model_type}' returned an error instead of a prediction: "
            f"{predictor_error}")
        self.model_type = model_type
        self.predictor_error = predictor_error


class PredictiveAnalyticsEngine:
    """Orchestrates predictive analytics, including risk analysis."""

    def __init__(self, config: Dict[str, Any], model_dir: str):
        """Initializes PredictiveAnalyticsEngine with config and components."""
        self.config = config
        self.model_dir = model_dir
        self.trainer = None
        self.predictor = None
        self.pattern_analyzer = None
        self.remediation_learner = None
        self.logger = get_logger('PredictiveAnalytics')
        self.initialize_components()

    def initialize_components(self):
        """Initialize all AI components"""
        try:
            # Config is either:
            # - aiComponents (preferred) with sub-keys like model_config/pattern_analyzer_config, OR
            # - a "comprehensive" config with those sub-keys at top-level, OR
            # - a model_config-like object (contains features/models directly).
            model_config = self.config.get('model_config')
            if model_config is None and 'features' in self.config and 'models' in self.config:
                model_config = self.config
            if model_config is None:
                model_config = {}

            pa_config = self.config.get('pattern_analyzer_config', {})
            remediation_learner_config = self.config.get(
                'remediation_learner_config', {})

            self.trainer = ArcModelTrainer(model_config)
            self.predictor = ArcPredictor(
                model_dir=self.model_dir, config=self.config)
            self.pattern_analyzer = PatternAnalyzer(config=pa_config)
            self.remediation_learner = ArcRemediationLearner(
                config=remediation_learner_config)
            try:
                self.remediation_learner.initialize_ai_components(
                    self.config, self.model_dir)
            except Exception as remediation_exc:
                self.logger.warning(
                    "Remediation learner initialization failed: %s. Continuing without learner.",
                    remediation_exc,)

            self.logger.info("All components initialized successfully")
        except Exception as e:
            self.logger.error(f"Component initialization failed: {str(e)}")
            raise

    def analyze_deployment_risk(
            self, server_data: Dict[str, Any],
            analysis_type: str = 'Full') -> Dict[str, Any]:
        """Analyzes deployment risk with the predictors analysis_type selects.

        Full runs the health, failure and anomaly predictors; Health, Failure and Anomaly run
        only that one. A skipped predictor's key holds None, and overall_risk is computed from
        the predictors that ran. Any other analysis_type raises ValueError before a predictor runs.
        """
        try:
            if (not isinstance(analysis_type, str)
                    or analysis_type not in ANALYSIS_TYPE_PREDICTORS):
                raise ValueError(
                    f"Unknown analysis_type {analysis_type!r}; expected one of: "
                    f"{', '.join(ANALYSIS_TYPE_PREDICTORS)}")
            predictor_methods = {
                'health_prediction': self.predictor.predict_health,
                'failure_prediction': self.predictor.predict_failures,
                'anomaly_detection': self.predictor.detect_anomalies,
            }
            predictions = dict.fromkeys(predictor_methods)
            for model_type in ANALYSIS_TYPE_PREDICTORS[analysis_type]:
                predictions[model_type] = predictor_methods[model_type](server_data)

            # A predictor reports a model or scaler file it did not find, or features it could not
            # prepare, as a dict with an 'error' key; stop before the risk code reads its keys (AR-44).
            for model_type in ANALYSIS_TYPE_PREDICTORS[analysis_type]:
                result = predictions[model_type]
                if 'error' in result:
                    raise ModelPredictionError(model_type, str(result['error']))

            health_prediction = predictions['health_prediction']
            failure_prediction = predictions['failure_prediction']
            anomaly_detection = predictions['anomaly_detection']

            # Analyze patterns
            patterns = self.pattern_analyzer.analyze_patterns(
                pd.DataFrame([server_data]))

            # Combine all insights
            risk_analysis = {
                'overall_risk': self._calculate_overall_risk(
                    health_prediction,
                    failure_prediction,
                    anomaly_detection
                ),
                'health_status': health_prediction,
                'failure_risk': failure_prediction,
                'anomalies': anomaly_detection,
                'patterns': patterns,
                'recommendations': self._generate_recommendations(
                    health_prediction,
                    failure_prediction,
                    anomaly_detection,
                    patterns
                )
            }

            return risk_analysis

        except Exception as e:
            self.logger.error(f"Risk analysis failed: {str(e)}")
            raise

    def record_remediation_outcome(
        self,
        remediation_payload: Dict[str, Any],
        consume_retrain_queue: bool = False,
    ) -> Dict[str, Any]:
        """Pass remediation outcomes to the learner and surface retrain signals."""
        if not self.remediation_learner:
            return {
                "status": "disabled",
                "reason": "remediation_learner not initialized"}

        self.remediation_learner.learn_from_remediation(remediation_payload)
        pending = (
            self.remediation_learner.consume_pending_retrain_requests()
            if consume_retrain_queue
            else self.remediation_learner.peek_pending_retrain_requests()
        )

        return {
            "status": "processed",
            "trainer_response": self.remediation_learner.trainer_last_response,
            "pending_retrain_requests": pending,
        }

    def export_retrain_requests(
            self, output_path: str, consume: bool = False) -> Dict[str, Any]:
        """Persist pending retrain requests to disk for orchestration workflows."""
        if not self.remediation_learner:
            return {
                "status": "disabled",
                "reason": "remediation_learner not initialized"}
        return self.remediation_learner.export_pending_retrain_requests(
            output_path, consume=consume)

    def _calculate_overall_risk(
        self,
        health: Optional[Dict[str, Any]],
        failure: Optional[Dict[str, Any]],
        anomaly: Optional[Dict[str, Any]]
    ) -> Dict[str, Any]:
        """Combine the predictors that ran (None = skipped) into one risk score.

        Each risk is weighted (health 0.4, failure 0.4, anomaly 0.2), with the weights divided
        by the sum of the weights of the predictors that ran (1.0 for Full), so a single
        predictor's score is its own risk.
        """
        try:
            terms = []  # (model type, risk, weight) for each predictor that ran
            if health is not None:
                terms.append(('health_prediction',
                              1 - health['prediction']['healthy_probability'], 0.4))
            if failure is not None:
                terms.append(('failure_prediction',
                              failure['prediction']['failure_probability'], 0.4))
            if anomaly is not None:
                terms.append(('anomaly_detection',
                              1 if anomaly['is_anomaly'] else 0, 0.2))

            # Each weight is divided by the total before it multiplies the risk, so one
            # predictor's score is exactly its risk (weight / weight == 1.0) and Full, whose
            # weights sum to 1.0, adds the same products as the formula before AR-25.
            total_weight = 0.0
            for _, _, weight in terms:
                total_weight += weight
            risk_score = 0.0
            for _, risk, weight in terms:
                risk_score += risk * (weight / total_weight)

            return {
                'score': risk_score,
                'level': self._get_risk_level(risk_score),
                'confidence': self._calculate_confidence(
                    health,
                    failure,
                    anomaly),
                'contributing_factors': self._identify_risk_factors(
                    health,
                    failure,
                    anomaly),
                'analysis_scope': [model_type for model_type, _, _ in terms]}

        except Exception as e:
            self.logger.error(f"Overall risk calculation failed: {str(e)}")
            raise

    def _get_risk_level(self, risk_score: float) -> str:
        """Determine risk level based on score"""
        if risk_score >= 0.8:
            return 'Critical'
        elif risk_score >= 0.6:
            return 'High'
        elif risk_score >= 0.4:
            return 'Medium'
        elif risk_score >= 0.2:
            return 'Low'
        return 'Minimal'

    def _calculate_confidence(
        self,
        health: Optional[Dict[str, Any]],
        failure: Optional[Dict[str, Any]],
        anomaly: Optional[Dict[str, Any]]
    ) -> Optional[float]:
        """Return how certain the health and failure models are, from 0.0 to 1.0.

        Each probability p gives abs(2p - 1): 1.0 at p = 0 or 1, 0.0 at p = 0.5.
        The result is the mean over P(healthy) and P(failure), for those of the
        two models that ran (None = skipped), clamped to [0, 1]; None when
        neither ran. It is model certainty, not a calibrated probability. The
        anomaly score is left out: IsolationForest's score_samples is not a
        probability.
        """
        certainties = []
        if health is not None:
            certainties.append(
                abs(2 * health['prediction']['healthy_probability'] - 1))
        if failure is not None:
            certainties.append(
                abs(2 * failure['prediction']['failure_probability'] - 1))
        if not certainties:
            return None
        return np.clip(np.mean(certainties), 0.0, 1.0)

    def _identify_risk_factors(
        self,
        health: Optional[Dict[str, Any]],
        failure: Optional[Dict[str, Any]],
        anomaly: Optional[Dict[str, Any]]
    ) -> List[Dict[str, Any]]:
        """Identify key factors contributing to risk (None = predictor skipped)"""
        risk_factors = []

        # Add health-related factors
        if health is not None and health['feature_impacts']:
            for feature, impact in health['feature_impacts'].items():
                if impact > 0.3:  # Significant impact threshold
                    risk_factors.append({
                        'factor': feature,
                        'impact': impact,
                        'category': 'Health'
                    })

        # Add failure-related factors
        if failure is not None and failure['feature_impacts']:
            for feature, impact in failure['feature_impacts'].items():
                if impact > 0.3:
                    risk_factors.append({
                        'factor': feature,
                        'impact': impact,
                        'category': 'Failure'
                    })

        # Add anomaly-related factors
        if anomaly is not None and anomaly['is_anomaly']:
            risk_factors.append({
                'factor': 'Anomalous Behavior',
                'impact': abs(anomaly['anomaly_score']),
                'category': 'Anomaly'
            })

        return sorted(risk_factors, key=lambda x: x['impact'], reverse=True)

    def _generate_recommendations(
        self,
        health: Optional[Dict[str, Any]],
        failure: Optional[Dict[str, Any]],
        anomaly: Optional[Dict[str, Any]],
        patterns: Dict[str, Any]
    ) -> List[Dict[str, Any]]:
        """Generate recommendations from the predictors that ran (None = skipped) and the patterns"""
        recommendations = []

        if health is not None:
            healthy_prob = health.get(
                'prediction', {}).get('healthy_probability')
            unhealthy_prob = health.get(
                'prediction', {}).get('unhealthy_probability')
            if unhealthy_prob is None and healthy_prob is not None:
                try:
                    unhealthy_prob = 1 - float(healthy_prob)
                except Exception:
                    unhealthy_prob = None

            # Add health-based recommendations
            if unhealthy_prob is not None and unhealthy_prob > 0.3:
                recommendations.extend(
                    self._get_health_recommendations(health))

        # Add failure prevention recommendations
        if (failure is not None
                and failure['prediction']['failure_probability'] > 0.3):
            recommendations.extend(self._get_failure_recommendations(failure))

        # Add anomaly-based recommendations
        if anomaly is not None and anomaly['is_anomaly']:
            recommendations.extend(self._get_anomaly_recommendations(anomaly))

        # Add pattern-based recommendations
        if patterns:
            recommendations.extend(self._get_pattern_recommendations(patterns))

        return sorted(
            recommendations,
            key=lambda x: x['priority'],
            reverse=True)

    def _get_health_recommendations(
            self, health: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate health-specific recommendations"""
        recommendations = []
        for feature, impact in health['feature_impacts'].items():
            if impact > 0.3:
                recommendations.append({
                    'category': 'Health',
                    'action': f"Improve {feature}",
                    'priority': impact,
                    'details': f"Address issues with {feature} to improve health score"
                })
        return recommendations

    def _get_failure_recommendations(
            self, failure: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate failure prevention recommendations"""
        recommendations = []
        for feature, impact in failure['feature_impacts'].items():
            if impact > 0.3:
                recommendations.append({
                    'category': 'Failure Prevention',
                    'action': f"Address {feature}",
                    'priority': impact,
                    'details': f"Mitigate potential failure risk related to {feature}"
                })
        return recommendations

    def _get_anomaly_recommendations(
            self, anomaly: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate anomaly-based recommendations"""
        return [{
            'category': 'Anomaly',
            'action': 'Investigate Anomalous Behavior',
            'priority': abs(anomaly['anomaly_score']),
            'details': 'Investigate and address detected anomalous behavior'
        }]

    def _get_pattern_recommendations(
            self, patterns: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate pattern-based recommendations"""
        def iter_recs(obj: Any) -> List[Dict[str, Any]]:
            collected: List[Dict[str, Any]] = []
            if isinstance(obj, dict):
                recs = obj.get('recommendations')
                if isinstance(recs, list):
                    for rec in recs:
                        if isinstance(rec, dict):
                            collected.append(rec)
                for v in obj.values():
                    collected.extend(iter_recs(v))
            elif isinstance(obj, list):
                for item in obj:
                    collected.extend(iter_recs(item))
            return collected

        # The same recommendation can sit at several levels (for example
        # performance and performance.resource_usage); keep the first copy
        # of each (action, details) pair, in the order found.
        recommendations: List[Dict[str, Any]] = []
        seen_recs = set()
        for rec in iter_recs(patterns):
            rec_key = (rec.get('action', ''), rec.get('details', ''))
            if rec_key in seen_recs:
                continue
            seen_recs.add(rec_key)
            recommendations.append(
                {
                    'category': 'Pattern',
                    'action': rec.get('action', ''),
                    'priority': rec.get('priority', 0.5),
                    'details': rec.get('details', ''),
                }
            )

        return recommendations
