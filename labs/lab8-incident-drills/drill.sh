#!/usr/bin/env bash
# Incident drills with a written record: alert -> evidence -> mitigation -> recovery.
#
#   ./drill.sh <drill> start      deploy the "bad release" (records the last good Helm revision)
#   ./drill.sh <drill> evidence   snapshot alerts, metrics, traces/logs/pod state into the record (run as often as you like)
#   ./drill.sh <drill> mitigate   helm rollback to the last good revision
#   ./drill.sh <drill> recover    wait for alerts to resolve and metrics to recover, then close the record
#
# Drills: slow-dependency | 5xx-regression | oom-kill
source "$(dirname "$0")/../lib.sh"
need kubectl helm curl python3

DRILL="${1:?drill: slow-dependency | 5xx-regression | oom-kill}"
ACTION="${2:?action: start | evidence | mitigate | recover}"
DIR="$(cd "$(dirname "$0")" && pwd)/records"
STATE="$DIR/.state-$DRILL"
mkdir -p "$DIR"

case "$DRILL" in
  slow-dependency)
    RELEASE=inventory-api; FAULT=(--set env.FAULT_LATENCY_MS=800)
    ALERTS="OrdersLatencySLOBurnFastLab InventoryApiHighLatencyP95"
    SYMPTOM="Orders are slow; latency SLO burning" ;;
  5xx-regression)
    RELEASE=inventory-api; FAULT=(--set env.FAULT_ERROR_RATE=0.3)
    ALERTS="OrdersAvailabilitySLOBurnFastLab InventoryApiHighErrorRate"
    SYMPTOM="Orders failing with 5xx; availability SLO burning" ;;
  oom-kill)
    RELEASE=orders-api; FAULT=(--set env.FAULT_MEMORY_LEAK_KB=1024)
    ALERTS="ShopContainerOOMKilled ShopPodRestarting"
    SYMPTOM="orders-api pods restarting" ;;
  *) echo "unknown drill: $DRILL"; exit 2 ;;
esac

now()     { date -u +%Y-%m-%dT%H:%M:%SZ; }
rev()     { helm -n shop history "$RELEASE" --max 1 -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["revision"])'; }
record()  { cat >> "$RECORD"; }
load()    { [ -f "$STATE" ] || { echo "No drill in progress. Run: $0 $DRILL start"; exit 1; }; source "$STATE"; }
promq()   { prom "$1" | python3 -c 'import sys; v=sys.stdin.read().strip(); print(v if v else "n/a")'; }

if [ "$ACTION" = "start" ]; then
  [ -f "$STATE" ] && { echo "Drill already running ($STATE). Finish it with: $0 $DRILL recover"; exit 1; }
  GOOD_REV=$(rev)
  RECORD="$DIR/$DRILL-$(date +%Y%m%d-%H%M).md"
  START_EPOCH=$(date +%s); START_ISO=$(now)
  cat > "$RECORD" <<EOF
# Incident record: $DRILL drill

| Field | Value |
|---|---|
| Drill started | $START_ISO |
| Service / Helm release | \`$RELEASE\` (last good revision **$GOOD_REV**) |
| Expected alerts | $(echo $ALERTS | sed 's/ /, /g') |
| Expected symptom | $SYMPTOM |

## Timeline
| Time (UTC) | Event |
|---|---|
| $START_ISO | Bad release deployed: \`helm upgrade $RELEASE --reuse-values ${FAULT[*]}\` |
EOF
  helm -n shop upgrade "$RELEASE" "$ROOT/helm/microservice" --reuse-values "${FAULT[@]}" --wait --timeout 5m >/dev/null
  echo "| $(now) | Bad release live as revision $(rev) |" >> "$RECORD"
  printf 'GOOD_REV=%s\nRECORD=%s\nSTART_EPOCH=%s\nSTART_ISO=%s\n' "$GOOD_REV" "$RECORD" "$START_EPOCH" "$START_ISO" > "$STATE"
  cat <<EOF

Bad release deployed. You're on call now. Recording to:
  $RECORD

1. Wait for the page:  kubectl -n monitoring logs -f deploy/alert-sink | grep ALERT_NOTIFICATION
   (expect: $ALERTS, within ~2-5 min. OOM takes a few minutes of traffic to fill memory)
2. Investigate in Grafana, X-Ray, CloudWatch, then capture evidence:  $0 $DRILL evidence
3. Mitigate:                                                           $0 $DRILL mitigate
4. Confirm recovery and close the record:                              $0 $DRILL recover
EOF
  exit 0
fi

load
port_forward monitoring kps-prometheus 19090 9090

case "$ACTION" in
evidence)
  T=$(now)
  echo "| $T | Evidence captured (see below) |" >> "$RECORD.timeline"
  {
    echo; echo "## Evidence @ $T"; echo
    echo "**Firing alerts (Prometheus):**"; echo '```'
    curl -fsS "http://localhost:19090/api/v1/alerts" | python3 -c '
import json,sys
for a in json.load(sys.stdin)["data"]["alerts"]:
    if a["state"]=="firing" and a["labels"]["alertname"]!="Watchdog":
        at, name, summ = a["activeAt"][:19], a["labels"]["alertname"], a["annotations"].get("summary", "")[:90]
        print(f"{at}  {name:<38} {summ}")' 2>/dev/null || echo "(query failed)"
    echo '```'
    echo "**Notifications received by the test receiver since the drill started:**"; echo '```'
    kubectl -n monitoring logs deploy/alert-sink --since-time="$START_ISO" 2>/dev/null | grep ALERT_NOTIFICATION || echo "(none yet)"
    echo '```'
    echo "**Metrics:**"; echo
    echo "| Query | Value |"; echo "|---|---|"
    q() { echo "| \`$1\` | $(promq "$2") |"; }
    case "$DRILL" in
      slow-dependency)
        q "orders p95 (s)"            'histogram_quantile(0.95, sum by (le) (rate(orders_http_request_duration_seconds_bucket{route="/orders",method="POST"}[5m])))'
        q "inventory p95 (s)"         'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{application="inventory-api",uri!~"/actuator.*"}[5m])))'
        q "latency SLO burn 5m"       'slo:orders_latency:burn_rate5m'
        q "share of orders > 500ms"   'slo:orders_latency:error_ratio_rate5m' ;;
      5xx-regression)
        q "orders 5xx ratio"          'sum(rate(orders_http_requests_total{status=~"5.."}[5m])) / clamp_min(sum(rate(orders_http_requests_total{route!="/healthz"}[5m])),1e-9)'
        q "inventory 5xx ratio"       'sum(rate(http_server_requests_seconds_count{application="inventory-api",status=~"5..",uri!~"/actuator.*"}[5m])) / clamp_min(sum(rate(http_server_requests_seconds_count{application="inventory-api",uri!~"/actuator.*"}[5m])),1e-9)'
        q "availability SLO burn 5m"  'slo:orders_availability:burn_rate5m'
        q "orders rejected (/s) by inventory_error" 'sum(rate(orders_rejected_total{reason="inventory_error"}[5m]))' ;;
      oom-kill)
        q "restarts in shop (15m)"    'sum(increase(kube_pod_container_status_restarts_total{namespace="shop",pod=~"orders-api.*"}[15m]))'
        q "max orders memory (MiB)"   'max(container_memory_working_set_bytes{namespace="shop",pod=~"orders-api.*",container="app"}) / 1048576'
        q "orders memory limit (MiB)" 'max(kube_pod_container_resource_limits{namespace="shop",pod=~"orders-api.*",resource="memory"}) / 1048576' ;;
    esac
    echo
    echo "**What changed (Helm values diff, last good rev $GOOD_REV vs current):**"; echo '```diff'
    diff <(helm -n shop get values "$RELEASE" --revision "$GOOD_REV" -o yaml) <(helm -n shop get values "$RELEASE" -o yaml) | grep '^[<>]' || echo "(no difference)"
    echo '```'
    if [ "$DRILL" = "oom-kill" ]; then
      echo "**Pod state:**"; echo '```'
      kubectl -n shop get pods -l app.kubernetes.io/instance=orders-api \
        -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,LAST_REASON:.status.containerStatuses[0].lastState.terminated.reason,EXIT:.status.containerStatuses[0].lastState.terminated.exitCode,FINISHED:.status.containerStatuses[0].lastState.terminated.finishedAt'
      echo '```'
    fi
    if command -v aws >/dev/null && [ "$DRILL" != "oom-kill" ]; then
      export AWS_REGION=$(tf_out region)
      filter='service("orders-api") AND responsetime > 0.5'
      [ "$DRILL" = "5xx-regression" ] && filter='service("inventory-api") AND (fault OR error)'
      tid=$(aws xray get-trace-summaries --start-time $(( $(date +%s) - 600 )) --end-time "$(date +%s)" \
              --filter-expression "$filter" --query 'TraceSummaries[0].Id' --output text 2>/dev/null || true)
      if [ -n "$tid" ] && [ "$tid" != "None" ]; then
        echo "**Example trace \`$tid\`** (filter \`$filter\`), slowest spans:"; echo '```'
        aws xray batch-get-traces --trace-ids "$tid" --output json | python3 -c '
import json,sys
t=json.load(sys.stdin)["Traces"][0]; out=[]
def walk(n, svc):
    out.append(((n.get("end_time",0)-n.get("start_time",0))*1000, svc, n["name"], n.get("fault",False) or n.get("error",False)))
    for c in n.get("subsegments",[]): walk(c, svc)
for s in t["Segments"]:
    d=json.loads(s["Document"]); walk(d, d["name"])
for ms,svc,name,bad in sorted(out, reverse=True)[:8]:
    flag = "FAULT/ERROR" if bad else ""
    print(f"{ms:8.1f} ms  {svc:<14} {name:<40} {flag}")'
        echo '```'
      fi
    fi
    echo
    echo "_Your analysis (what the evidence says, and what you ruled out):_"
    echo
  } | tee -a "$RECORD.evidence"
  ;;

mitigate)
  T0=$(now)
  helm -n shop rollback "$RELEASE" "$GOOD_REV" --wait --timeout 5m >/dev/null
  echo "| $T0 | Mitigation: \`helm rollback $RELEASE $GOOD_REV\` (now revision $(rev)) |" >> "$RECORD.timeline"
  echo "MITIGATE_EPOCH=$(date +%s)" >> "$STATE"
  pass "rolled back $RELEASE to the configuration of revision $GOOD_REV"
  info "Alternative for a bad *image*: GitHub > Actions > $RELEASE > Run workflow > rollback_to_sha=<last good SHA>"
  info "Next: $0 $DRILL recover"
  ;;

recover)
  [ -n "${MITIGATE_EPOCH:-}" ] || { echo "Run '$0 $DRILL mitigate' first"; exit 1; }
  info "waiting for alerts to clear (up to 12 min)..."
  end=$((SECONDS + 720)); cleared=""
  while (( SECONDS < end )); do
    firing=$(firing_alerts || true)
    still=""; for a in $ALERTS; do echo "$firing" | grep -qx "$a" && still="$still $a"; done
    [ -z "$still" ] && { cleared=yes; break; }
    sleep 15
  done
  T=$(now)
  [ -n "$cleared" ] && pass "drill alerts no longer firing" || fail "still firing:$still"
  resolved=$(kubectl -n monitoring logs deploy/alert-sink --since-time="$START_ISO" 2>/dev/null | grep 'ALERT_NOTIFICATION status=resolved' || true)
  [ -n "$resolved" ] && pass "resolved notification(s) received" || warn "no resolved notification yet (group_interval is 1m)"
  case "$DRILL" in
    slow-dependency) v=$(promq 'slo:orders_latency:error_ratio_rate1m'); info "share of slow orders (1m): $v" ;;
    5xx-regression)  v=$(promq 'slo:orders_availability:error_ratio_rate1m'); info "orders 5xx ratio (1m): $v" ;;
    oom-kill)        v=$(promq 'sum(increase(kube_pod_container_status_restarts_total{namespace="shop",pod=~"orders-api.*"}[3m]))'); info "restarts in last 3m: $v" ;;
  esac
  first_fire=$(kubectl -n monitoring logs deploy/alert-sink --since-time="$START_ISO" 2>/dev/null | grep -m1 'ALERT_NOTIFICATION status=firing' || true)
  {
    echo "| $T | Recovery confirmed: drill alerts cleared, key metric back to $v |"
    echo
  } >> "$RECORD.timeline"
  dur() { python3 -c "s=int($1); print(f'{s//60}m {s%60:02d}s')"; }
  {
    cat "$RECORD.timeline" 2>/dev/null
    echo
    echo "## Summary"
    echo
    echo "| | |"; echo "|---|---|"
    echo "| **Alert** | $(echo "$first_fire" | sed 's/ALERT_NOTIFICATION //' | head -c 200) |"
    echo "| **Evidence** | see Evidence sections below |"
    echo "| **Mitigation** | \`helm rollback $RELEASE $GOOD_REV\`, $(dur $((MITIGATE_EPOCH - START_EPOCH))) after the bad release |"
    echo "| **Recovery** | alerts cleared $(dur $(( $(date +%s) - START_EPOCH ))) after the bad release |"
    echo "| Resolved notifications | $(echo "$resolved" | wc -l | tr -d ' ') |"
    echo
    echo "## Follow-ups (fill in)"
    echo "- Detection: did the right alert fire first? Could it have fired sooner?"
    echo "- Prevention: what test, canary or limit would have caught this before production?"
    echo
    cat "$RECORD.evidence" 2>/dev/null
  } >> "$RECORD"
  rm -f "$RECORD.timeline" "$RECORD.evidence" "$STATE"
  echo; echo "Incident record closed: $RECORD"
  summary
  ;;
*) echo "unknown action: $ACTION"; exit 2 ;;
esac
