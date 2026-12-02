#!/usr/bin/env bash
# End-to-end check of Alertmanager routing:
#   1. pushes a synthetic alert into Alertmanager's API
#   2. waits for the test receiver (alert-sink) to log a FIRING notification
#   3. marks the alert as ended
#   4. waits for a RESOLVED notification
# Usage: ./scripts/verify-alerting.sh
set -euo pipefail

NS=monitoring
ALERT=PipelineTestAlert
PORT=19093
RUN_ID=$(date +%s)
START=$(date -u +%Y-%m-%dT%H:%M:%SZ)   # only count notifications from this run

kubectl -n "$NS" rollout status deploy/alert-sink --timeout=60s >/dev/null
kubectl -n "$NS" port-forward svc/kps-alertmanager "$PORT:9093" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
sleep 3

post_alert() {   # $1 = endsAt (empty for "still firing")
  local ends=""
  [[ -n "$1" ]] && ends=",\"endsAt\":\"$1\""
  curl -fsS -X POST "http://localhost:$PORT/api/v2/alerts" -H 'Content-Type: application/json' -d "[{
    \"labels\": {\"alertname\":\"$ALERT\",\"severity\":\"info\",\"namespace\":\"shop\",\"run\":\"$RUN_ID\"},
    \"annotations\": {\"summary\":\"Synthetic alert from verify-alerting.sh\",\"description\":\"run $RUN_ID\"},
    \"startsAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"$ends
  }]"
}

wait_for() {     # $1 = status to look for, $2 = timeout seconds
  local deadline=$((SECONDS + $2))
  while (( SECONDS < deadline )); do
    if kubectl -n "$NS" logs deploy/alert-sink --since-time="$START" 2>/dev/null \
         | grep "ALERT_NOTIFICATION status=$1" | grep -q "$ALERT\[$1\]"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

echo "==> Sending $ALERT (run $RUN_ID)"
post_alert ""
if wait_for firing 90; then echo "PASS: firing notification received"; else echo "FAIL: no firing notification"; exit 1; fi

echo "==> Resolving $ALERT"
post_alert "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if wait_for resolved 150; then echo "PASS: resolved notification received"; else echo "FAIL: no resolved notification"; exit 1; fi

echo
echo "Alertmanager routing verified. Notifications seen by the test receiver:"
kubectl -n "$NS" logs deploy/alert-sink --since-time="$START" | grep ALERT_NOTIFICATION | tail -5
