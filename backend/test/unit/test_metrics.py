import pytest
from fastapi.testclient import TestClient
from prometheus_client import REGISTRY

from core import metrics
from core.config import settings
from main import main_app


def _sample(name: str, labels: dict[str, str] | None = None) -> float:
    return REGISTRY.get_sample_value(name, labels or {}) or 0.0


def test_metrics_endpoint_exposes_http_and_business_metrics() -> None:
    client = TestClient(main_app)
    path = settings.api_prefix.self + "/v1/location/location-shares/not-an-id/records"
    client.get(path)

    response = client.get(settings.api_prefix.metrics)

    assert response.status_code == 200
    body = response.text
    assert "location_requests_created_total" in body
    assert "messages_sent_total" in body
    assert (
        'http_requests_total{handler="/api/v1/location/location-shares/'
        '{request_id}/records",method="GET",status="422"}' in body
    )
    assert 'handler="/metrics"' not in body


def test_track_message_sent_counts_ok() -> None:
    labels = {"channel": "sms", "status": "ok"}
    before = _sample("messages_sent_total", labels)

    with metrics.track_message_sent("sms"):
        pass

    assert _sample("messages_sent_total", labels) == before + 1


def test_track_message_sent_counts_error_and_reraises() -> None:
    labels = {"channel": "whatsapp", "status": "error"}
    before = _sample("messages_sent_total", labels)

    with pytest.raises(RuntimeError):
        with metrics.track_message_sent("whatsapp"):
            raise RuntimeError("gateway down")

    assert _sample("messages_sent_total", labels) == before + 1
