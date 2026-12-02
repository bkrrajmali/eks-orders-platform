# Lab 6: Structured logging and distributed tracing

**Build:** JSON logs from both services that carry the trace ID, shipped to CloudWatch Logs; OpenTelemetry traces exported to X-Ray.
**You'll know it works when:** you find an **Orders → Inventory trace** in X-Ray, and its **trace ID finds the matching log lines from both services** in CloudWatch.

## How the trace ID gets into the logs

| | Orders API (Python) | Inventory API (Java) |
|---|---|---|
| Tracing | OpenTelemetry SDK + FastAPI/httpx auto-instrumentation, custom spans `orders.reserve_inventory`, `orders.save_order`; `AwsXRayIdGenerator` | ADOT Java agent (auto-instruments Spring MVC), `@WithSpan` on `inventory.reserve_stock` and the fault spans |
| Propagation | W3C `traceparent` header on the httpx call | agent extracts it, so both services share one trace ID |
| Log format | one JSON object per line (`JsonFormatter` in `telemetry.py`) | Spring Boot 3.4 structured logging, `logging.structured.format.console: ecs` |
| Trace ID in logs | `trace_id` (W3C hex) **and `xray_trace_id`** (`1-xxxxxxxx-yyyy…`) | `TraceIdLoggingFilter` puts **`xray_trace_id`** in the MDC; the ECS formatter writes MDC keys into each line |
| Shipping | stdout → Fluent Bit (CloudWatch Observability add-on) → `/aws/containerinsights/demoeks/application` | same |

X-Ray displays trace IDs as `1-<8 hex: epoch seconds>-<24 hex>`. That's the same 128-bit ID as the W3C one, formatted differently.
Logging it in X-Ray form means you can paste straight from the console into Logs Insights.

## Steps (with traffic running from lab 5)

**Automated:**
```bash
./labs/lab6-logs-and-traces/verify.sh
```
The verifier:
1. picks a recent successful trace that touches both services (`service("orders-api") AND service("inventory-api") AND ok`)
2. lists its segments and spans, with timings
3. runs a Logs Insights query for that trace ID and checks that lines came back from **both** `orders-api-*` and `inventory-api-*` pods

**By hand (do it once):**
1. Go to **CloudWatch → X-Ray traces → Traces**. Filter with `service("inventory-api") AND ok`, then open a `POST /orders` trace.
2. Look at the timeline:
   - `orders-api` → `orders.reserve_inventory` → HTTP POST
   - inside that, `inventory-api` → `inventory.reserve_stock`
   - then `orders.save_order`
3. Copy the trace ID from the top of the page.
4. Go to **CloudWatch → Logs Insights**, pick log group `/aws/containerinsights/demoeks/application`, and run:
   ```
   fields @timestamp, kubernetes.pod_name, log
   | filter @message like "1-PASTE-TRACE-ID"
   | sort @timestamp asc
   ```
   You should see `order created` from orders-api and `reserved 3 x SKU-…` from inventory-api.
5. Go the other way. Find an error log, and use its `xray_trace_id` to open the trace:
   ```
   fields @timestamp, kubernetes.pod_name, log
   | filter kubernetes.namespace_name = "shop" and log like /WARN|ERROR|out of stock/
   | sort @timestamp desc | limit 20
   ```

## Questions to answer

1. Container logs reach CloudWatch with a short delay (often under a minute). Why isn't it zero?
2. What happens to the trace if Inventory is called without the `traceparent` header? Try `curl` from inside the cluster.
3. Why put the trace ID in logs instead of logs in traces?
