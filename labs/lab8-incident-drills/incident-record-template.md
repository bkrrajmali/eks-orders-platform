# Incident record: <title>

| Field | Value |
|---|---|
| Date / duration | 2026-12-01 14:02–14:13 UTC (11 min) |
| Severity | SEV-2: orders degraded, not down |
| Service / release | `inventory-api`, Helm revision 7 (bad), rolled back to revision 6 |
| Incident commander | you |

## Timeline (UTC)
| Time | Event |
|---|---|
| 14:02:10 | Bad release deployed (revision 7) |
| 14:05:40 | **Alert**: `OrdersLatencySLOBurnFastLab` fired at the receiver; `InventoryApiHighLatencyP95` 40 s later |
| 14:07:00 | Investigation: SLO dashboard shows latency burn 20x; p95 for Orders 0.82 s, Inventory 0.80 s |
| 14:08:30 | X-Ray trace `1-674c…`: 805 ms of 812 ms in `inventory.slow_dependency_call` |
| 14:09:10 | **Mitigation**: `helm rollback inventory-api 6` |
| 14:13:20 | **Recovery**: alerts resolved, p95 back to 12 ms, slow-order ratio 0% |

## Alert
- What fired, when, and how far it was from the start (time to detect): ~3.5 min.
- Was it the right alert? SLO burn = user impact, so yes. The symptom alert confirmed which service.

## Evidence
- Metrics: queries and values (paste from `drill.sh evidence`)
- Trace: ID + the span that held the time or fault
- Logs: Logs Insights query + key lines
- Kubernetes: pod state, events, `lastState`
- What changed: Helm values diff between revisions 6 and 7

## Mitigation
- Action: `helm rollback inventory-api 6` (or Actions → inventory-api → Run workflow with `rollback_to_sha=<sha>` for a bad image)
- Why rollback over fix-forward: fastest return to a known-good state; root-cause later

## Recovery
- How you confirmed it: alerts resolved notifications, SLI back above objective, burn rate < 1
- Error budget consumed: <from the SLO dashboard>

## Root cause and follow-ups
- Root cause:
- Detection improvement:
- Prevention (test / canary / limit / review):
