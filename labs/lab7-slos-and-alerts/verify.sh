#!/usr/bin/env bash
# Lab 7 check: SLO rules loaded and computing; optionally burn budget and see the alert fire and resolve.
# Usage: ./verify.sh [--drill availability|latency]
source "$(dirname "$0")/../lib.sh"
need kubectl curl python3

DRILL=""
[ "${1:-}" = "--drill" ] && DRILL="${2:?availability or latency}"

port_forward monitoring kps-prometheus 19090 9090

step "SLO rules loaded"
rules=$(curl -fsS "http://localhost:19090/api/v1/rules")
for g in slo-orders_availability-recording slo-orders_availability-alerts slo-orders_latency-recording slo-orders_latency-alerts; do
  echo "$rules" | python3 -c "import json,sys; sys.exit(0 if any(g['name']=='$g' for g in json.load(sys.stdin)['data']['groups']) else 1)" \
    && pass "rule group $g" || fail "rule group $g missing (kubectl apply -f observability/prometheus/slo-rules.yaml)"
done
n=$(echo "$rules" | python3 -c "import json,sys; print(sum(1 for g in json.load(sys.stdin)['data']['groups'] for r in g['rules'] if r['type']=='alerting' and 'SLOBurn' in r['name']))")
[ "$n" -eq 8 ] && pass "8 burn-rate alerts (fast/slow/ticket/lab × 2 SLOs)" || fail "$n burn-rate alerts loaded, expected 8"
bad=$(echo "$rules" | python3 -c "import json,sys; print(' '.join(r['name'] for g in json.load(sys.stdin)['data']['groups'] for r in g['rules'] if r.get('health')!='ok'))")
[ -z "$bad" ] && pass "all rules evaluating without errors" || fail "rules with errors: $bad"

step "SLIs"
for slo in orders_availability orders_latency; do
  obj=$(prom "slo:$slo:objective"); sli=$(prom "slo:$slo:sli_30d")
  eb=$(prom "slo:$slo:error_budget_remaining_30d"); br=$(prom "slo:$slo:burn_rate1h")
  if is_number "$sli"; then
    pass "$(python3 -c "print(f'$slo: SLI {float(\"$sli\"):.3%} vs objective {float(\"$obj\"):.1%} | budget left {float(\"$eb\"):.1%} | burn 1h {float(\"${br:-0}\"):.2f}x')")"
  else fail "$slo SLI has no data. Is traffic running?"; fi
done

[ -z "$DRILL" ] && { summary; exit $?; }

# ------------------------------------------------------------------- drill ---
need helm
case "$DRILL" in
  availability) ALERT=OrdersAvailabilitySLOBurnFastLab; FAULT=(--set env.FAULT_ERROR_RATE=0.3) ;;
  latency)      ALERT=OrdersLatencySLOBurnFastLab;      FAULT=(--set env.FAULT_LATENCY_MS=800) ;;
  *) echo "unknown drill $DRILL"; exit 2 ;;
esac

step "Drill: burn the $DRILL budget"
rate=$(prom 'sum(rate(orders_http_requests_total{route="/orders",method="POST"}[2m]))')
is_positive "$rate" || { fail "no POST /orders traffic. Start traffic/generate_traffic.py first"; summary || exit 1; }
START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
info "$(date +%T) bad release: helm upgrade inventory-api ${FAULT[*]}"
helm -n shop upgrade inventory-api "$ROOT/helm/microservice" --reuse-values "${FAULT[@]}" --wait --timeout 5m >/dev/null
pass "fault injected (helm revision $(helm -n shop history inventory-api --max 1 -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["revision"])'))"

sink_has() { kubectl -n monitoring logs deploy/alert-sink --since-time="$START" 2>/dev/null | grep "ALERT_NOTIFICATION status=$1" | grep -q "$ALERT\[$1\]"; }
alert_firing() { firing_alerts | grep -qx "$ALERT"; }
wait_until() { local secs=$1; shift; local end=$((SECONDS + secs)); while (( SECONDS < end )); do "$@" && return 0; sleep 10; done; return 1; }

info "waiting for $ALERT to fire (up to 6 min)..."
if wait_until 360 alert_firing; then
  pass "$(date +%T) $ALERT firing in Prometheus"
else fail "$ALERT never fired"; fi
wait_until 120 sink_has firing && pass "$(date +%T) test receiver got the FIRING notification" || fail "no firing notification at alert-sink"
info "burn rate 5m now: $(prom "slo:orders_${DRILL}:burn_rate5m")x"

step "Mitigate: helm rollback"
helm -n shop rollback inventory-api --wait --timeout 5m >/dev/null
pass "$(date +%T) rolled back to revision $(helm -n shop history inventory-api --max 1 -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["revision"])') (config of the previous good release)"

info "waiting for $ALERT to resolve (up to 10 min; the 5m window has to drain)..."
wait_until 600 sink_has resolved && pass "$(date +%T) test receiver got the RESOLVED notification" || fail "no resolved notification"

summary
