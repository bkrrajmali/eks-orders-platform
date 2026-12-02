"""Tracing and structured logging setup for the Orders API.

Tracing is only switched on when OTEL_EXPORTER_OTLP_ENDPOINT is set, so the
service (and its unit tests) run fine on a laptop without a collector.
"""

import json
import logging
import os
import sys

from opentelemetry import trace

SERVICE_NAME = os.getenv("OTEL_SERVICE_NAME", "orders-api")


def setup_tracing(app) -> None:
    if not os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT"):
        logging.getLogger(__name__).info("OTEL_EXPORTER_OTLP_ENDPOINT not set; tracing disabled")
        return

    # Imported lazily so the dependency cost is only paid when tracing is on.
    from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
    from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
    from opentelemetry.instrumentation.httpx import HTTPXClientInstrumentor
    from opentelemetry.sdk.extension.aws.trace import AwsXRayIdGenerator
    from opentelemetry.sdk.resources import Resource
    from opentelemetry.sdk.trace import TracerProvider
    from opentelemetry.sdk.trace.export import BatchSpanProcessor

    provider = TracerProvider(
        resource=Resource.create({"service.name": SERVICE_NAME}),
        # X-Ray needs the first 8 hex chars of a trace ID to be a Unix timestamp.
        id_generator=AwsXRayIdGenerator(),
    )
    # Endpoint comes from OTEL_EXPORTER_OTLP_ENDPOINT (+ /v1/traces is appended).
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(provider)

    HTTPXClientInstrumentor().instrument()  # outgoing calls to Inventory API
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz,metrics")


class JsonFormatter(logging.Formatter):
    """One JSON object per line, with the current trace ID for log/trace correlation."""

    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "timestamp": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname,
            "service": SERVICE_NAME,
            "logger": record.name,
            "message": record.getMessage(),
        }
        ctx = trace.get_current_span().get_span_context()
        if ctx.is_valid:
            hex_id = format(ctx.trace_id, "032x")
            entry["trace_id"] = hex_id
            # Same format the X-Ray console shows, so you can search CloudWatch with it (lab 6).
            entry["xray_trace_id"] = f"1-{hex_id[:8]}-{hex_id[8:]}"
            entry["span_id"] = format(ctx.span_id, "016x")
        for key in ("order_id", "sku", "quantity", "status", "reason"):
            if hasattr(record, key):
                entry[key] = getattr(record, key)
        if record.exc_info:
            entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(entry)


def configure_logging() -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(os.getenv("LOG_LEVEL", "INFO"))
    logging.getLogger("httpx").setLevel(logging.WARNING)  # one line per outbound call is too noisy
