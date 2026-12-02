# Lab 8: Run incident drills and roll back

**Build:** three rehearsed incidents, each handled the way you would in production.
**You'll know it works when:** for each drill you have a written record of the **alert**, the **evidence**, the **mitigation** (a rollback) and the **recovery**.
`drill.sh` writes these to `records/`.

| Drill | Bad release | Should page | Where the evidence is |
|---|---|---|---|
| **slow-dependency** | inventory-api with `FAULT_LATENCY_MS=800` (simulated slow downstream) | `OrdersLatencySLOBurnFastLab`, `InventoryApiHighLatencyP95` | Grafana p95 for both services, X-Ray: span `inventory.slow_dependency_call` ≈ 800 ms |
| **5xx-regression** | inventory-api with `FAULT_ERROR_RATE=0.3` | `OrdersAvailabilitySLOBurnFastLab`, `InventoryApiHighErrorRate` | Grafana 5xx ratio, `orders_rejected_total{reason="inventory_error"}`, X-Ray fault traces, CloudWatch `injected fault` logs |
| **oom-kill** | orders-api with `FAULT_MEMORY_LEAK_KB=1024` (keeps 1 MB per order) | `ShopContainerOOMKilled`, `ShopPodRestarting` | Memory panel saw-tooth up to the 256 Mi limit, `lastState.terminated.reason=OOMKilled`, exit code 137, Container Insights pod restarts |

Every drill is a **Helm release**, so mitigation is the real rollback mechanism: `helm rollback <release> <last-good-revision>`.
If a bad *image* had shipped, you'd do the same through GitHub Actions: **Actions → inventory-api (or orders-api) → Run workflow → `rollback_to_sha`=<last good SHA>**.
That redeploys an existing immutable image without rebuilding.

## Steps (per drill, traffic running at ~10 rps)

```bash
D=slow-dependency            # then 5xx-regression, then oom-kill

./labs/lab8-incident-drills/drill.sh $D start      # deploys the bad release, opens records/$D-<time>.md
kubectl -n monitoring logs -f deploy/alert-sink | grep ALERT_NOTIFICATION     # wait for the page
```
**Investigate like it's real** before peeking at the table above:
- **Grafana → Shop: SLOs:** which SLO is burning, and how fast?
- **Grafana → Shop: Orders & Inventory:** is it Orders or Inventory? Errors, latency, or restarts?
- **X-Ray:** open a slow or faulted trace and find which span holds the time or the fault.
- **CloudWatch Logs Insights** (application log group): search with the trace ID, or for `ERROR` / `injected fault`.
- **Container Insights / kubectl:** check restarts, `kubectl -n shop describe pod <pod>` (Last State), and memory against the limit.

```bash
./labs/lab8-incident-drills/drill.sh $D evidence   # snapshot into the record; run again after you dig further
./labs/lab8-incident-drills/drill.sh $D mitigate   # helm rollback to the last good revision
./labs/lab8-incident-drills/drill.sh $D recover    # waits for alerts to clear, writes timeline + summary
```

Then open `labs/lab8-incident-drills/records/$D-*.md` and fill in the *analysis* and *follow-ups*.
`incident-record-template.md` shows what a finished record looks like.

## Things to notice

- **slow-dependency:** Orders' own code is fast. In X-Ray, `orders.reserve_inventory` wraps the whole 800 ms, and inside Inventory it's all
  `inventory.slow_dependency_call`, while `inventory.reserve_stock` takes under 1 ms. A trace tells you *where*; metrics alone only tell you *that*.
- **5xx-regression:** Inventory returns 503 and Orders turns that into 502. Both services' error alerts fire, but the SLO alert is the one that tells you users are hurt.
- **oom-kill:** the Python process doesn't log an error. The kernel kills it, so the evidence is in Kubernetes (`OOMKilled`, exit 137) and in the memory graph, not in app logs.
  Ask yourself whether raising the memory limit would really have fixed it.
