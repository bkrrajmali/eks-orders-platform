import httpx
import pytest
from fastapi.testclient import TestClient

from app.main import app


def make_client(handler):
    """TestClient whose outgoing Inventory calls are answered by `handler`."""
    client = TestClient(app)
    client.__enter__()
    app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    return client


@pytest.fixture
def inventory_ok():
    def handler(request: httpx.Request) -> httpx.Response:
        assert request.url.path == "/inventory/SKU-1001/reserve"
        return httpx.Response(200, json={"sku": "SKU-1001", "reserved": 2, "remaining": 98})

    client = make_client(handler)
    yield client
    client.__exit__(None, None, None)


def test_healthz(inventory_ok):
    assert inventory_ok.get("/healthz").json() == {"status": "ok"}


def test_create_and_fetch_order(inventory_ok):
    resp = inventory_ok.post("/orders", json={"sku": "SKU-1001", "quantity": 2})
    assert resp.status_code == 201
    order = resp.json()
    assert order["status"] == "CONFIRMED"

    fetched = inventory_ok.get(f"/orders/{order['id']}")
    assert fetched.status_code == 200
    assert fetched.json()["sku"] == "SKU-1001"


def test_validation_rejects_bad_quantity(inventory_ok):
    assert inventory_ok.post("/orders", json={"sku": "SKU-1001", "quantity": 0}).status_code == 422


@pytest.mark.parametrize(
    "inventory_status, expected",
    [(404, 404), (409, 409), (500, 502), (503, 502)],
)
def test_inventory_errors_are_mapped(inventory_status, expected):
    client = make_client(lambda req: httpx.Response(inventory_status, json={}))
    try:
        assert client.post("/orders", json={"sku": "SKU-9", "quantity": 1}).status_code == expected
    finally:
        client.__exit__(None, None, None)


def test_inventory_down_returns_503():
    def handler(request):
        raise httpx.ConnectError("boom", request=request)

    client = make_client(handler)
    try:
        assert client.post("/orders", json={"sku": "SKU-1", "quantity": 1}).status_code == 503
    finally:
        client.__exit__(None, None, None)


def test_metrics_use_route_templates(inventory_ok):
    inventory_ok.get("/orders/does-not-exist")
    body = inventory_ok.get("/metrics").text
    assert 'orders_http_requests_total{method="GET",route="/orders/{order_id}",status="404"}' in body
    assert "orders_created_total" in body
