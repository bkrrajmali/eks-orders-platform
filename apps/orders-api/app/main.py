"""Orders API: accepts orders and reserves stock in the Inventory API."""

import logging
import os
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import httpx
from opentelemetry import trace
from opentelemetry.trace import Status, StatusCode
from fastapi import FastAPI, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from pydantic import BaseModel, Field

from .telemetry import configure_logging, setup_tracing

configure_logging()
log = logging.getLogger("orders")
# Named spans become X-Ray subsegments, so a trace shows which step took the time.
tracer = trace.get_tracer("orders-api")

INVENTORY_URL = os.getenv("INVENTORY_URL", "http://inventory-api").rstrip("/")
INVENTORY_TIMEOUT = float(os.getenv("INVENTORY_TIMEOUT_SECONDS", "2.0"))

# Chaos knob for the OOMKilled drill (lab 8): keep N KB per created order forever.
FAULT_MEMORY_LEAK_KB = int(os.getenv("FAULT_MEMORY_LEAK_KB", "0"))
_LEAKED: list[bytes] = []

# ---------------------------------------------------------------- metrics ---
REQUESTS = Counter(
    "orders_http_requests_total", "HTTP requests handled", ["method", "route", "status"]
)
LATENCY = Histogram(
    "orders_http_request_duration_seconds",
    "HTTP request latency",
    ["method", "route"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)
ORDERS_CREATED = Counter("orders_created_total", "Orders created successfully")
ORDERS_REJECTED = Counter("orders_rejected_total", "Orders rejected", ["reason"])


# ------------------------------------------------------------------ model ---
class OrderIn(BaseModel):
    sku: str = Field(min_length=1, max_length=64)
    quantity: int = Field(gt=0, le=100)


class Order(OrderIn):
    id: str
    status: str
    created_at: str


ORDERS: dict[str, Order] = {}  # in-memory on purpose; this project is about the platform


# -------------------------------------------------------------------- app ---
@asynccontextmanager
async def lifespan(app: FastAPI):
    app.state.http = httpx.AsyncClient(timeout=INVENTORY_TIMEOUT)
    yield
    await app.state.http.aclose()


app = FastAPI(title="Orders API", version="1.0.0", lifespan=lifespan)
setup_tracing(app)


@app.middleware("http")
async def record_metrics(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        path = route.path if route is not None else "unmatched"  # avoids label explosion
        if path != "/metrics":
            REQUESTS.labels(request.method, path, str(status)).inc()
            LATENCY.labels(request.method, path).observe(time.perf_counter() - start)


@app.get("/healthz")
async def healthz():
    return {"status": "ok"}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/orders")
async def list_orders(limit: int = 50):
    return list(ORDERS.values())[-limit:]


@app.get("/orders/{order_id}")
async def get_order(order_id: str):
    order = ORDERS.get(order_id)
    if order is None:
        raise HTTPException(status_code=404, detail="order not found")
    return order


@app.post("/orders", status_code=201)
async def create_order(order_in: OrderIn, request: Request):
    client: httpx.AsyncClient = request.app.state.http
    extra = {"sku": order_in.sku, "quantity": order_in.quantity}

    # Span 1: the call to Inventory (the httpx auto-instrumented span nests inside it)
    with tracer.start_as_current_span("orders.reserve_inventory") as span:
        span.set_attribute("order.sku", order_in.sku)
        span.set_attribute("order.quantity", order_in.quantity)
        try:
            resp = await client.post(
                f"{INVENTORY_URL}/inventory/{order_in.sku}/reserve",
                json={"quantity": order_in.quantity},
            )
        except httpx.HTTPError as exc:
            span.record_exception(exc)
            span.set_status(Status(StatusCode.ERROR, "inventory unreachable"))
            ORDERS_REJECTED.labels("inventory_unavailable").inc()
            log.error("inventory call failed: %s", exc, extra={**extra, "reason": "inventory_unavailable"})
            raise HTTPException(status_code=503, detail="inventory service unavailable")
        span.set_attribute("inventory.status_code", resp.status_code)

    if resp.status_code == 404:
        ORDERS_REJECTED.labels("unknown_sku").inc()
        log.warning("unknown sku", extra={**extra, "reason": "unknown_sku"})
        raise HTTPException(status_code=404, detail=f"unknown sku {order_in.sku}")
    if resp.status_code == 409:
        ORDERS_REJECTED.labels("out_of_stock").inc()
        log.warning("out of stock", extra={**extra, "reason": "out_of_stock"})
        raise HTTPException(status_code=409, detail="insufficient stock")
    if resp.status_code >= 400:
        ORDERS_REJECTED.labels("inventory_error").inc()
        log.error("inventory returned %s", resp.status_code, extra={**extra, "reason": "inventory_error"})
        raise HTTPException(status_code=502, detail="inventory service error")

    # Span 2: persisting the order (in memory here; a database call in a real service)
    with tracer.start_as_current_span("orders.save_order") as span:
        order = Order(
            id=str(uuid.uuid4()),
            status="CONFIRMED",
            created_at=datetime.now(timezone.utc).isoformat(),
            **order_in.model_dump(),
        )
        span.set_attribute("order.id", order.id)
        ORDERS[order.id] = order
        if len(ORDERS) > 10_000:  # keep memory bounded under synthetic traffic
            ORDERS.pop(next(iter(ORDERS)))

    if FAULT_MEMORY_LEAK_KB > 0:
        _LEAKED.append(b"x" * (FAULT_MEMORY_LEAK_KB * 1024))  # filled bytes, so RSS really grows

    ORDERS_CREATED.inc()
    log.info("order created", extra={**extra, "order_id": order.id})
    return order
