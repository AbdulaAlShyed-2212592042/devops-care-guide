import logging

from fastapi.testclient import TestClient

from main import APP_VERSION, app

client = TestClient(app)


def test_root_returns_service_metadata() -> None:
    response = client.get("/")

    assert response.status_code == 200
    assert response.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": APP_VERSION,
    }


def test_health_returns_healthy_status() -> None:
    response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {"status": "healthy"}


def test_metrics_exposes_request_error_and_latency_metrics() -> None:
    client.get("/")
    client.get("/path-that-does-not-exist")

    response = client.get("/metrics")

    assert response.status_code == 200
    assert 'http_requests_total{method="GET",path="/",status="200"}' in response.text
    assert 'http_errors_total{method="GET",path="unmatched",status="404"} 1.0' in response.text
    bucket_lines = [
        line
        for line in response.text.splitlines()
        if line.startswith("http_request_duration_seconds_bucket{")
    ]
    assert any(
        'method="GET"' in line and 'path="/"' in line and 'le="' in line
        for line in bucket_lines
    )


def test_metrics_scrape_does_not_count_itself() -> None:
    before = [
        line
        for line in client.get("/metrics").text.splitlines()
        if line.startswith("http_requests_total{")
    ]

    client.get("/metrics")

    after = [
        line
        for line in client.get("/metrics").text.splitlines()
        if line.startswith("http_requests_total{")
    ]
    assert before == after


def test_client_error_is_logged_as_warning(caplog) -> None:
    with caplog.at_level(logging.WARNING, logger="care_guide"):
        response = client.get("/path-that-does-not-exist")

    assert response.status_code == 404
    record = next(record for record in caplog.records if record.name == "care_guide")
    assert record.levelno == logging.WARNING
    assert record.path == "unmatched"
    assert record.status_code == 404
