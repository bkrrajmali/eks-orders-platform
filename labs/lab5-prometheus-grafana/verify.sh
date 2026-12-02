#!/usr/bin/env bash
# Lab 5 check: both app scrape targets UP; traffic, errors and latency queryable in Prometheus AND via Grafana.
source "$(dirname "$0")/../lib.sh"
need kubectl curl python3

port_forward monitoring kps-prometheus 19090 9090
port_forward monitoring kps-grafana 13000 80

step "Scrape targets"
targets=$(curl -fsS "http://localhost:19090/api/v1/targets?state=active")
for svc in orders-api inventory-api; do
  res=$(echo "$targets" | python3 -c "
import json,sys
t=[x for x in json.load(sys.stdin)['data']['activeTargets'] if x['scrapePool'].startswith('serviceMonitor/shop/$svc/')]
up=[x for x in t if x['health']=='up']
print(len(up), len(t), (t[0]['scrapeUrl'] if t else ''), ';'.join(x.get('lastError','') for x in t if x['health']!='up'))")
  read -r up total url err <<<"$res"
  if [ "$total" -gt 0 ] && [ "$up" = "$total" ]; then pass "$svc: $up/$total targets UP ($url)"
  else fail "$svc: $up/$total targets UP ${err:+- $err}"; fi
done

step "Traffic, errors, latency in Prometheus"
o_rate=$(prom 'sum(rate(orders_http_requests_total{route!="/healthz"}[5m]))')
i_rate=$(prom 'sum(rate(http_server_requests_seconds_count{application="inventory-api",uri!~"/actuator.*"}[5m]))')
is_positive "$o_rate" && pass "orders traffic: $(printf '%.2f' "$o_rate") req/s" || fail "no orders traffic. Is traffic/generate_traffic.py running?"
is_positive "$i_rate" && pass "inventory traffic: $(printf '%.2f' "$i_rate") req/s" || fail "no inventory traffic"
o_err=$(prom 'sum(rate(orders_http_requests_total{status=~"5.."}[5m])) / clamp_min(sum(rate(orders_http_requests_total{route!="/healthz"}[5m])), 1e-9)')
is_number "$o_err" && pass "orders 5xx ratio: $(python3 -c "print(f'{float(\"$o_err\"):.2%}')")" || fail "5xx ratio query returned nothing"
o_p95=$(prom 'histogram_quantile(0.95, sum by (le) (rate(orders_http_request_duration_seconds_bucket{route!="/healthz"}[5m])))')
i_p95=$(prom 'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{application="inventory-api",uri!~"/actuator.*"}[5m])))')
is_number "$o_p95" && pass "orders p95: $(python3 -c "print(f'{float(\"$o_p95\")*1000:.0f} ms')")" || fail "orders p95 is empty/NaN"
is_number "$i_p95" && pass "inventory p95: $(python3 -c "print(f'{float(\"$i_p95\")*1000:.0f} ms')")" || fail "inventory p95 is empty/NaN"

step "Grafana queries Prometheus"
PW=$(kubectl -n monitoring get secret kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d)
G="http://localhost:13000"
check "Grafana API healthy" curl -fsS -u "admin:$PW" "$G/api/health"
ds=$(curl -fsS -u "admin:$PW" "$G/api/datasources" | python3 -c '
import json,sys
d=[x for x in json.load(sys.stdin) if x["type"]=="prometheus" and x.get("isDefault")]
print(d[0]["uid"] if d else "")')
[ -n "$ds" ] && pass "default data source is Prometheus (uid $ds)" || fail "no default Prometheus data source"
via=$(curl -fsS -u "admin:$PW" --get "$G/api/datasources/proxy/uid/$ds/api/v1/query" \
        --data-urlencode 'query=sum(rate(orders_http_requests_total[5m]))' |
      python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")' 2>/dev/null || true)
is_positive "$via" && pass "PromQL through Grafana's data source returns $(printf '%.2f' "$via") req/s" || fail "query through Grafana failed"
for t in "Shop: Orders & Inventory" "Shop: SLOs"; do
  n=$(curl -fsS -u "admin:$PW" --get "$G/api/search" --data-urlencode "query=$t" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
  [ "$n" -ge 1 ] && pass "dashboard \"$t\" provisioned" || fail "dashboard \"$t\" missing"
done

summary
