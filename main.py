import json
import logging
import os
import sys
import time
from datetime import datetime, timezone

from fastapi import FastAPI, Request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from starlette.responses import Response

APP_VERSION = "1.0.0"
PORT = int(os.getenv("PORT", "8000"))
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
ENVIRONMENT = os.getenv("ENVIRONMENT", "development")

REQUEST_COUNT = Counter(
    "http_requests_total",
    "Total HTTP requests",
    ("method", "path", "status"),
)
ERROR_COUNT = Counter(
    "http_errors_total",
    "Total HTTP error responses",
    ("method", "path", "status"),
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ("method", "path"),
)


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        log_entry = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
            "environment": ENVIRONMENT,
        }
        for field in (
            "method",
            "path",
            "status_code",
            "duration_seconds",
            "client_addr",
            "request_line",
        ):
            if hasattr(record, field):
                log_entry[field] = getattr(record, field)
        if record.exc_info:
            log_entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(log_entry)


def configure_logging() -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    for logger_name in ("", "uvicorn", "uvicorn.error", "uvicorn.access"):
        logger = logging.getLogger(logger_name)
        logger.handlers.clear()
        logger.addHandler(handler)
        logger.setLevel(LOG_LEVEL)
        logger.propagate = False


configure_logging()
logger = logging.getLogger("care_guide")

app = FastAPI(title="Care Guide DevOps Service", version=APP_VERSION)


@app.middleware("http")
async def record_request_metrics(request: Request, call_next):
    if request.url.path == "/metrics":
        return await call_next(request)

    started_at = time.perf_counter()
    path = "unmatched"
    try:
        response = await call_next(request)
    except Exception:
        duration = time.perf_counter() - started_at
        route = request.scope.get("route")
        path = getattr(route, "path", path)
        labels = (request.method, path, "500")
        REQUEST_COUNT.labels(*labels).inc()
        ERROR_COUNT.labels(*labels).inc()
        REQUEST_LATENCY.labels(request.method, path).observe(duration)
        logger.exception(
            "request failed",
            extra={
                "method": request.method,
                "path": path,
                "status_code": 500,
                "duration_seconds": duration,
            },
        )
        raise

    duration = time.perf_counter() - started_at
    route = request.scope.get("route")
    path = getattr(route, "path", path)
    labels = (request.method, path, str(response.status_code))
    REQUEST_COUNT.labels(*labels).inc()
    if response.status_code >= 400:
        ERROR_COUNT.labels(*labels).inc()
    REQUEST_LATENCY.labels(request.method, path).observe(duration)
    log_level = (
        logging.ERROR
        if response.status_code >= 500
        else logging.WARNING
        if response.status_code >= 400
        else logging.INFO
    )
    logger.log(
        log_level,
        "request completed",
        extra={
            "method": request.method,
            "path": path,
            "status_code": response.status_code,
            "duration_seconds": duration,
        },
    )
    return response


@app.get("/")
async def read_root() -> dict[str, str]:
    return {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": APP_VERSION,
    }


@app.get("/health")
async def health_check() -> dict[str, str]:
    return {"status": "healthy"}


@app.get("/metrics", include_in_schema=False)
async def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        app,
        host="0.0.0.0",
        port=PORT,
        log_config=None,
        access_log=True,
        timeout_graceful_shutdown=30,
    )
