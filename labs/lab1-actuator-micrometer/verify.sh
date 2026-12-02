#!/usr/bin/env bash
# Lab 1 check: generate traffic, then find HTTP request counters and latency buckets.
# Usage: ./verify.sh [base-url]   (default http://localhost:8080)
source "$(dirname "$0")/../lib.sh"
need curl python3

BASE="${1:-http://localhost:8080}"
URI='uri="/inventory/{sku}/reserve"'

step "Service is up"
check "GET /actuator/health returns UP" sh -c "curl -fsS '$BASE/actuator/health' | grep -q UP"

step "Generating traffic"
reserve() { curl -s -o /dev/null -w '%{http_code}\n' -X POST "$BASE/inventory/$1/reserve" -H 'Content-Type: application/json' -d "{\"quantity\": $2}"; }
codes=$(
  for i in $(seq 1 40); do reserve SKU-1001 1; done
  for i in $(seq 1 5);  do reserve SKU-NOPE 1; done      # 404
  for i in $(seq 1 3);  do reserve SKU-1005 100; done    # 409 (only 25 in stock)
  for i in $(seq 1 3);  do reserve SKU-1001 0; done      # 400 (validation)
  for i in $(seq 1 10); do curl -s -o /dev/null -w '%{http_code}\n' "$BASE/inventory"; done
)
info "responses: $(echo "$codes" | sort | uniq -c | tr '\n' ' ')"

step "Scraping /actuator/prometheus"
METRICS=$(curl -fsS "$BASE/actuator/prometheus")

series() { echo "$METRICS" | grep -E "^$1\{" | grep -F "$URI" | grep -F "status=\"$2\"" || true; }
value()  { series "$1" "$2" | head -1 | awk '{print $NF}'; }

for status in 200 404 409 400; do
  v=$(value http_server_requests_seconds_count "$status")
  if is_positive "${v:-0}"; then pass "request counter for POST reserve status=$status = $v"
  else fail "no request counter for POST reserve status=$status"; fi
done

buckets=$(series http_server_requests_seconds_bucket 200 | wc -l | tr -d ' ')
if [ "$buckets" -gt 5 ]; then pass "latency histogram has $buckets buckets for status=200"
else fail "latency buckets missing (is percentiles-histogram enabled?)"; fi

inf=$(series http_server_requests_seconds_bucket 200 | grep -F 'le="+Inf"' | awk '{print $NF}')
cnt=$(value http_server_requests_seconds_count 200)
if [ -n "$inf" ] && python3 -c "import sys; sys.exit(0 if float('$inf')==float('$cnt') else 1)"; then
  pass "buckets are cumulative: le=\"+Inf\" ($inf) == _count ($cnt)"
else fail "le=\"+Inf\" bucket ($inf) != _count ($cnt)"; fi

check "every series carries application=\"inventory-api\"" sh -c "echo \"\$0\" | grep -F '$URI' | grep -q 'application=\"inventory-api\"'" "$METRICS"
check "business counter inventory_reservations_total{result=\"reserved\"} present" sh -c "echo \"\$0\" | grep -q '^inventory_reservations_total{.*result=\"reserved\"'" "$METRICS"

step "Sample output"
series http_server_requests_seconds_count 200 | sed 's/^/       /'
series http_server_requests_seconds_bucket 200 | head -4 | sed 's/^/       /'
info "..."
s=$(value http_server_requests_seconds_sum 200)
info "average latency (sum/count) = $(python3 -c "print(f'{float('$s')/float('$cnt')*1000:.2f} ms')")"

summary
