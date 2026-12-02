# Lab 1: Instrument Spring Boot locally with Actuator and Micrometer

**Build:** the Inventory API exposes Prometheus metrics through Spring Boot Actuator and Micrometer.
**You'll know it works when:** after generating traffic, you can find the HTTP request **counters** and **latency histogram buckets** in `/actuator/prometheus`.

Runs on your laptop. No AWS cost.

## What's already wired up

| Piece | File | Why |
|---|---|---|
| `spring-boot-starter-actuator` | `apps/inventory-api/pom.xml` | Adds the `/actuator/*` endpoints |
| `micrometer-registry-prometheus` | same | Makes Micrometer publish in Prometheus text format at `/actuator/prometheus` |
| `management.endpoints.web.exposure.include: health,info,prometheus` | `src/main/resources/application.yml` | Actuator only exposes `health` over HTTP by default |
| `management.metrics.distribution.percentiles-histogram.http.server.requests: true` | same | Without it you get count/sum/max but **no `_bucket` series**, so no p95 in Prometheus |
| `management.metrics.tags.application` | same | Adds `application="inventory-api"` to every metric |
| `meters.counter("inventory.reservations", "result", …)` | `InventoryService.java` | A business metric next to the automatic HTTP ones |

Micrometer names map to Prometheus like this: `http.server.requests` (a Timer) becomes
`http_server_requests_seconds_count`, `_sum`, `_max` and `_bucket{le=...}`.
`inventory.reservations` (a Counter) becomes `inventory_reservations_total`.

## Steps

**1. Start the service.** Pick one option:

```bash
# Option A: Docker (no local JDK needed)
docker build --target runtime -t inventory-api:lab1 apps/inventory-api
docker run --rm -p 8080:8080 -e OTEL_JAVAAGENT_ENABLED=false inventory-api:lab1

# Option B: JDK 21 + Maven
cd apps/inventory-api && mvn spring-boot:run
```

**2. In another terminal, run the verifier.** It generates traffic (successes, 404s, 409s, 400s) and then inspects the metrics:

```bash
./labs/lab1-actuator-micrometer/verify.sh            # default http://localhost:8080
```

**3. Explore by hand:**

```bash
curl -s localhost:8080/actuator/prometheus | grep 'http_server_requests_seconds_count{.*reserve'
curl -s localhost:8080/actuator/prometheus | grep 'http_server_requests_seconds_bucket{.*reserve.*status="200"' | head
curl -s localhost:8080/actuator/prometheus | grep inventory_reservations_total
```

## Questions to answer

1. Why do 404, 409 and 400 responses all share `uri="/inventory/{sku}/reserve"` and not the real SKU? (Hint: cardinality.)
2. Work out the average latency from `_sum / _count`. Why can't you get p95 from those two numbers alone?
3. Comment out `percentiles-histogram` and restart. Which series disappear?
4. Bucket counts are **cumulative**: the `le="+Inf"` bucket equals `_count`. Check it.
