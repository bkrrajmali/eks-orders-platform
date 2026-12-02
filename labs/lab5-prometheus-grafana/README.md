# Lab 5: Set up Prometheus and Grafana

**Build:** kube-prometheus-stack (installed by `scripts/bootstrap-cluster.sh`), with a `ServiceMonitor` per service (from the Helm chart) and two provisioned dashboards.
**You'll know it works when:** **both application scrape targets are UP**, and you can graph **traffic, errors and latency** in Grafana,
with Grafana querying Prometheus as its data source.

## How scraping is wired

```
Helm chart ─creates─▶ ServiceMonitor (shop/orders-api: port http, path /metrics)
                      ServiceMonitor (shop/inventory-api: port http, path /actuator/prometheus)
Prometheus Operator ─watches ServiceMonitors─▶ generates Prometheus scrape config
Prometheus ─scrapes every 15s─▶ pod IPs behind each Service
Grafana ─datasource "Prometheus" (uid: prometheus)─▶ PromQL
```
`serviceMonitorSelectorNilUsesHelmValues: false` in `observability/prometheus/kube-prometheus-stack-values.yaml` lets Prometheus pick up
ServiceMonitors from any namespace. Without it, only ones labelled with the Helm release are scraped, which is a classic trap.

## Steps

```bash
ALB=http://$(kubectl -n shop get ingress orders-api -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
python3 traffic/generate_traffic.py --url "$ALB" --rps 10 --duration 0 &      # leave running for labs 5-8

./labs/lab5-prometheus-grafana/verify.sh
```

Then look for yourself:
```bash
kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090    # Status -> Targets
kubectl -n monitoring port-forward svc/kps-grafana 3000:80         # admin / password below
kubectl -n monitoring get secret kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo
```
In Grafana:
1. Go to **Dashboards → Shop: Orders & Inventory**.
2. Build one panel yourself in **Explore** with these three queries:

| Signal | PromQL |
|---|---|
| Traffic | `sum by (route) (rate(orders_http_requests_total{route!="/healthz"}[1m]))` |
| Errors | `sum(rate(orders_http_requests_total{status=~"5.."}[5m])) / sum(rate(orders_http_requests_total[5m]))` |
| Latency p95 | `histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{application="inventory-api",uri!~"/actuator.*"}[5m])))` |

## Questions to answer

1. Scale Orders to 3 pods (`kubectl -n shop scale deploy orders-api --replicas 3`). How many orders-api targets appear, and why does `sum()` still give one total?
2. Why use `rate()` over a counter, never the raw value?
3. Why does `histogram_quantile` need `sum by (le)` before it, not after?
