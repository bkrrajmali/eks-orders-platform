#!/usr/bin/env bash
# Lab 6 check: find an Orders -> Inventory trace in X-Ray, then find both services' logs for it in CloudWatch.
# Usage: ./verify.sh [xray-trace-id]
source "$(dirname "$0")/../lib.sh"
need terraform aws python3

REGION=$(tf_out region); CLUSTER=$(tf_out cluster_name)
export AWS_REGION=$REGION
LOG_GROUP="/aws/containerinsights/$CLUSTER/application"

step "Find an Orders -> Inventory trace in X-Ray"
TRACE="${1:-}"
if [ -z "$TRACE" ]; then
  now=$(date +%s)
  TRACE=$(aws xray get-trace-summaries --start-time $((now - 900)) --end-time $((now - 60)) \
            --filter-expression 'service("orders-api") AND service("inventory-api") AND ok' \
            --query 'TraceSummaries[0].Id' --output text 2>/dev/null || true)
fi
if [ -z "$TRACE" ] || [ "$TRACE" = "None" ]; then
  fail "no Orders->Inventory trace in the last 15 min. Is traffic running? Check: kubectl -n observability logs deploy/otel-collector"
  summary || exit 1
fi
pass "trace $TRACE"

aws xray batch-get-traces --trace-ids "$TRACE" --output json > /tmp/lab6-trace.json
python3 - "$TRACE" <<'PY' && pass "trace contains segments from both orders-api and inventory-api" || fail "trace does not span both services"
import json, sys
t = json.load(open("/tmp/lab6-trace.json"))["Traces"][0]
segs = [json.loads(s["Document"]) for s in t["Segments"]]
names = {s["name"] for s in segs}

def walk(node, depth):
    dur = (node.get("end_time", 0) - node.get("start_time", 0)) * 1000
    print(f'       {"  " * depth}{node["name"]:<45} {dur:8.1f} ms')
    for c in sorted(node.get("subsegments", []), key=lambda c: c.get("start_time", 0)):
        walk(c, depth + 1)

print(f'       duration {t["Duration"]*1000:.1f} ms, services: {", ".join(sorted(names))}')
for s in sorted(segs, key=lambda s: s["start_time"]):
    if s["name"] in ("orders-api", "inventory-api"):
        walk(s, 0)
sys.exit(0 if {"orders-api", "inventory-api"} <= names else 1)
PY

step "Find the matching logs in CloudWatch ($LOG_GROUP)"
QUERY="fields @timestamp, kubernetes.pod_name, log | filter @message like \"$TRACE\" | sort @timestamp asc | limit 50"
found=""
for attempt in 1 2 3 4; do
  qid=$(aws logs start-query --log-group-name "$LOG_GROUP" --start-time $(( $(date +%s) - 3600 )) --end-time "$(date +%s)" \
          --query-string "$QUERY" --query queryId --output text)
  for _ in $(seq 1 30); do
    aws logs get-query-results --query-id "$qid" --output json > /tmp/lab6-logs.json
    st=$(python3 -c 'import json; print(json.load(open("/tmp/lab6-logs.json"))["status"])')
    [ "$st" = "Complete" ] && break; sleep 2
  done
  found=$(python3 -c '
import json
rows=[{f["field"]:f["value"] for f in r} for r in json.load(open("/tmp/lab6-logs.json"))["results"]]
pods={r.get("kubernetes.pod_name","").rsplit("-",2)[0] for r in rows}
print(" ".join(sorted(p for p in pods if p)))')
  [[ "$found" == *inventory-api* && "$found" == *orders-api* ]] && break
  info "attempt $attempt: logs from [$found] so far; waiting 30s for ingestion..."; sleep 30
done
[[ "$found" == *orders-api* ]]    && pass "orders-api log lines carry trace $TRACE"    || fail "no orders-api logs for the trace"
[[ "$found" == *inventory-api* ]] && pass "inventory-api log lines carry trace $TRACE" || fail "no inventory-api logs for the trace"
python3 - <<'PY'
import json
for r in json.load(open("/tmp/lab6-logs.json"))["results"][:6]:
    d = {f["field"]: f["value"] for f in r}
    msg = d.get("log", "")
    try:
        msg = json.loads(msg).get("message", msg)
    except Exception:
        pass
    ts, pod = d.get("@timestamp", "")[11:23], d.get("kubernetes.pod_name", "")
    print(f"       {ts}  {pod:<36} {msg[:70]}")
PY

summary
