"""Request telemetry for the API.

Two layers, both optional at runtime and neither touching forecasting logic:

1. A structured log line per request — method, path, status, latency and a
   request id — written to stdout as JSON. Every host this API runs on
   (Container Apps, Render, a laptop) captures stdout, and Container Apps
   ships it to Log Analytics where it can be queried with KQL without any
   further setup.

2. OpenTelemetry export to Application Insights, switched on only when
   APPLICATIONINSIGHTS_CONNECTION_STRING is set. That adds distributed traces,
   including the outbound call to the LLM provider on /api/commentary/live —
   the one request whose latency and failure rate depend on a third party.

The request id is taken from an incoming X-Request-ID header when present
(so a trace can be followed from the frontend) and generated otherwise. It
is returned on every response, errors included, so a user reporting a
problem can quote it.
"""

from __future__ import annotations

import json
import logging
import os
import re
import sys
import time
import uuid

from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import Response

REQUEST_ID_HEADER = "X-Request-ID"

# Accept a caller's id only if it looks like one. The value is echoed into
# logs and response headers, so an arbitrary string would be a log-injection
# and header-splitting vector.
_VALID_REQUEST_ID = re.compile(r"^[A-Za-z0-9._-]{1,128}$")

logger = logging.getLogger("fpa.api")


class _JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "ts": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname,
            "logger": record.name,
            "msg": record.getMessage(),
        }
        payload.update(getattr(record, "fields", {}))
        return json.dumps(payload, default=str)


def configure_logging() -> None:
    """Idempotent: safe under uvicorn's --reload and repeated test imports."""
    if any(getattr(h, "_fpa_json", False) for h in logger.handlers):
        return
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(_JsonFormatter())
    handler._fpa_json = True  # type: ignore[attr-defined]
    logger.addHandler(handler)
    logger.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
    logger.propagate = False


def _request_id(request: Request) -> str:
    incoming = request.headers.get(REQUEST_ID_HEADER, "")
    return incoming if _VALID_REQUEST_ID.match(incoming) else uuid.uuid4().hex


class RequestLogMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next) -> Response:
        rid = _request_id(request)
        request.state.request_id = rid
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
            response.headers[REQUEST_ID_HEADER] = rid
            return response
        finally:
            # The health probe fires every few seconds on every host; logging
            # it would bury the requests anyone actually wants to see.
            if request.url.path != "/api/health":
                logger.info(
                    "request",
                    extra={
                        "fields": {
                            "request_id": rid,
                            "method": request.method,
                            "path": request.url.path,
                            "client": request.query_params.get("client"),
                            "status": status,
                            "duration_ms": round((time.perf_counter() - start) * 1000, 1),
                        }
                    },
                )


def configure_azure_monitor() -> bool:
    """Export traces to Application Insights if a connection string is set.

    Returns whether export was enabled. A missing package or a bad string
    must never stop the API from starting — telemetry is not worth an outage.
    """
    if not os.getenv("APPLICATIONINSIGHTS_CONNECTION_STRING"):
        return False
    try:
        from azure.monitor.opentelemetry import configure_azure_monitor as _configure
    except ImportError:
        logger.warning("azure-monitor-opentelemetry not installed; telemetry export off")
        return False
    try:
        _configure(logger_name="fpa.api")
    except Exception as exc:  # noqa: BLE001 — see docstring
        logger.warning("Application Insights export failed to start: %s", exc)
        return False
    return True
