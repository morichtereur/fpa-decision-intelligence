"""Request telemetry: ids, the log line, and that telemetry never breaks the API."""

from __future__ import annotations

import json
import logging

import pytest
from fastapi.testclient import TestClient

from api import observability
from api.main import app

client = TestClient(app)


def test_every_response_carries_a_request_id():
    r = client.get("/api/clients")
    assert r.status_code == 200
    rid = r.headers[observability.REQUEST_ID_HEADER]
    assert len(rid) == 32


def test_error_responses_carry_a_request_id_too():
    r = client.get("/api/outlook", params={"client": "no_such_client"})
    assert r.status_code == 404
    assert observability.REQUEST_ID_HEADER in r.headers


def test_a_wellformed_caller_id_is_propagated():
    r = client.get("/api/clients", headers={"X-Request-ID": "trace-abc.123"})
    assert r.headers["X-Request-ID"] == "trace-abc.123"


@pytest.mark.parametrize("bad", ["a b", "x" * 200, "id\r\nSet-Cookie: s=1", ""])
def test_a_malformed_caller_id_is_replaced_not_echoed(bad):
    r = client.get("/api/clients", headers={"X-Request-ID": bad})
    assert r.headers["X-Request-ID"] != bad
    assert len(r.headers["X-Request-ID"]) == 32


def test_request_id_is_readable_by_browser_code():
    r = client.get(
        "/api/clients",
        headers={"Origin": "http://localhost:3000"},
    )
    exposed = r.headers.get("access-control-expose-headers", "")
    assert "X-Request-ID" in exposed


def _capture(caplog_records):
    return [json.loads(observability._JsonFormatter().format(rec)) for rec in caplog_records]


def test_request_is_logged_as_structured_json(caplog):
    observability.logger.propagate = True
    try:
        with caplog.at_level(logging.INFO, logger="fpa.api"):
            r = client.get("/api/outlook", params={"client": "adidas"})
    finally:
        observability.logger.propagate = False
    lines = [l for l in _capture(caplog.records) if l["msg"] == "request"]
    assert lines, "no request log line written"
    line = lines[-1]
    assert line["path"] == "/api/outlook"
    assert line["status"] == 200
    assert line["client"] == "adidas"
    assert line["request_id"] == r.headers["X-Request-ID"]
    assert isinstance(line["duration_ms"], float)


def test_health_probe_is_not_logged(caplog):
    observability.logger.propagate = True
    try:
        with caplog.at_level(logging.INFO, logger="fpa.api"):
            client.get("/api/health")
    finally:
        observability.logger.propagate = False
    assert not [r for r in caplog.records if getattr(r, "fields", {}).get("path") == "/api/health"]


def test_azure_monitor_stays_off_without_a_connection_string(monkeypatch):
    monkeypatch.delenv("APPLICATIONINSIGHTS_CONNECTION_STRING", raising=False)
    assert observability.configure_azure_monitor() is False


def test_azure_monitor_failure_does_not_raise(monkeypatch):
    """A broken telemetry config must degrade to no telemetry, not a crash."""
    monkeypatch.setenv("APPLICATIONINSIGHTS_CONNECTION_STRING", "not-a-valid-string")
    assert observability.configure_azure_monitor() is False
