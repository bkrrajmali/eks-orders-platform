# EKS Orders Platform: CI/CD + Observability on AWS

Two microservices on Amazon EKS, shipped by a GitHub Actions pipeline. They're observed with:

- **metrics:** Prometheus, Grafana and Alertmanager
- **logs and infrastructure health:** CloudWatch Logs and Container Insights
- **traces:** OpenTelemetry to AWS X-Ray

```
GitHub ──▶ GitHub Actions ──push──▶ Amazon ECR    (OIDC: no AWS keys in GitHub)
              │                         │ pull
              └──helm upgrade──▶  ┌─────▼──────────────── EKS ──────────────────────┐
Synthetic traffic ──▶ ALB ──────▶ │ orders-api (FastAPI) ──▶ inventory-api           │
                                  │        │            (Spring Boot)                │
                                  │  /metrics ◀── Prometheus ──▶ Grafana             │
                                  │                   └──▶ Alertmanager ──▶ test     │
                                  │                                        receiver  │
                                  │  stdout ──▶ CloudWatch Observability add-on      │
                                  │             (Fluent Bit + CW agent) ──▶ CloudWatch│
                                  │  OTLP   ──▶ OTel Collector ──▶ AWS X-Ray         │
                                  └──────────────────────────────────────────────────┘
```

## 👉 Start here: [`labs/README.md`](labs/README.md)

The project is built in 9 hands-on labs. Each one has a guide and a `verify.sh` that proves it works:

| Lab | Build | Proof |
|---|---|---|
| 1 | Spring Boot + Actuator + Micrometer (local) | request counters + latency buckets in `/actuator/prometheus` |
| 2 | Docker images + Helm chart (local kind) | readiness, requests/limits, zero-error rolling update |
| 3 | Terraform: ECR, VPC, GitHub OIDC role, EKS, IRSA | ECR + EKS healthy; CI identity usable only by your repo's `main`, limited to 2 ECR repos and the `shop` namespace |
| 4 | GitHub Actions pipeline | immutable image tagged with the full Git SHA, deployed and smoke-tested |
| 5 | Prometheus + Grafana | both scrape targets UP; traffic/errors/latency via Grafana |
| 6 | Structured logs + OpenTelemetry/X-Ray | trace ID from an Orders→Inventory trace finds both services' CloudWatch logs |
| 7 | SLIs, SLOs, burn-rate alerts | 99.9% / 95%<500ms (30d); short-window lab alert fires and resolves |
| 8 | Incident drills + rollback | slow dependency, 5xx regression, OOMKill: alert, evidence, mitigation, recovery recorded |
| 9 | Teardown | audit finds no ALB, NAT, telemetry or other project resources left |

## Where each tool is used

| Tool | Used for | Config |
|---|---|---|
| Prometheus + Grafana | request rate, 5xx ratio, p95, pod restarts, CPU throttling, SLOs | `observability/prometheus/`, `observability/grafana/*.json` |
| Alertmanager | routing to a test receiver; firing + resolved notifications | `kube-prometheus-stack-values.yaml`, `observability/alertmanager/alert-sink.yaml`, `scripts/verify-alerting.sh` |
| CloudWatch Logs + Container Insights | container log search; EKS workload and infra health | `amazon-cloudwatch-observability` add-on (terraform-aws-eks-platform `apps.tf`) |
| OpenTelemetry + X-Ray | follow Orders → Inventory; find the slow span | `apps/*/` instrumentation, `observability/otel/` |

## Repository layout

| Path | What |
|---|---|
| `apps/orders-api` | Python 3.12 / FastAPI, Prometheus client, OpenTelemetry SDK, JSON logs |
| `apps/inventory-api` | Java 21 / Spring Boot 3.4, Actuator + Micrometer, ADOT agent, ECS JSON logs |
| `helm/` | one generic chart + per-service values |
| *(infrastructure)* | lives in [terraform-aws-eks-platform](https://github.com/bkrrajmali/terraform-aws-eks-platform) (root config, S3 state, its own GitHub Actions) using [aws-eks-modules](https://github.com/bkrrajmali/aws-eks-modules). Clone both next to this repo. |
| `k8s/deployer-rbac.yaml` | `shop` namespace + the Role the CI/CD identity is bound to |
| `.github/workflows/orders-api.yml`, `inventory-api.yml` | one pipeline per service; each calls `_service-pipeline.yml`: 1 · build & unit test → 2 · image + Trivy scan (+ push on main) → 3 · deploy → 4 · smoke test; `rollback_to_sha` input |
| `observability/` | Prometheus values, alert + SLO rules (`gen_slo_rules.py`), dashboards, collector, test receiver |
| `scripts/` | `bootstrap-cluster.sh`, `verify-alerting.sh`, `teardown.sh` |
| `labs/` | the 9 labs |
| `traffic/generate_traffic.py` | synthetic traffic through the ALB |

### API

| Orders API (public via ALB) | Inventory API (internal only) |
|---|---|
| `GET /healthz` | `GET /actuator/health/{liveness,readiness}` |
| `GET /orders`, `GET /orders/{id}` | `GET /inventory`, `GET /inventory/{sku}` |
| `POST /orders` `{"sku":"SKU-1001","quantity":2}` | `POST /inventory/{sku}/reserve` `{"quantity":2}` |
| `GET /metrics` | `GET /actuator/prometheus` |

`POST /orders` calls Inventory to reserve stock. Responses: `201` created, `404` unknown SKU, `409` out of stock,
`502` Inventory error, `503` Inventory unreachable. Seeded SKUs: `SKU-1001` … `SKU-1005`
(`SKU-1005` has only 25 units, so you'll see some 409s). Stock refills every 30 s.

### Fault switches (for labs 7–8)

| Env var (Helm `env.*`) | Service | Effect |
|---|---|---|
| `FAULT_LATENCY_MS=800` | inventory-api | 800 ms inside span `inventory.slow_dependency_call` |
| `FAULT_ERROR_RATE=0.3` | inventory-api | 30% of requests return 503 (Orders returns 502) |
| `FAULT_CPU_BURN_MS=300` | inventory-api | busy loop inside `inventory.cpu_intensive_work` → CPU throttling |
| `FAULT_MEMORY_LEAK_KB=1024` | orders-api | keeps 1 MB per order → OOMKilled at the 256 Mi limit |

## ⚠️ Cost

The infrastructure behind labs 3–8 costs roughly **US $6–7/day** in `us-east-1`. That covers the EKS control plane (~$2.40),
3× t3.medium nodes (1 system + 2 user, ~$3), the NAT gateway (~$1.10 + data) and the ALB (~$0.55).
Container Insights, CloudWatch Logs and X-Ray add small usage-based charges on top. GitHub Actions minutes are free for public repos.
**Finish every AWS session with lab 9** (`scripts/teardown.sh` + its audit). Labs 1–2 are free.

## Quick rebuild (after you've done the labs once)

```bash
# GitHub: terraform-aws-eks-platform -> Actions -> Terraform EKS -> Run workflow (prod, apply)
aws eks update-kubeconfig --name demoeks --region us-east-1
./scripts/bootstrap-cluster.sh            # add-ons, alert receiver, rules, dashboards, RBAC
# GitHub: Actions -> inventory-api -> Run workflow, then Actions -> orders-api -> Run workflow
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Deploy job: `Unauthorized` from kubectl/helm | `aws eks list-access-entries --cluster-name demoeks` should list `shop-github-actions`. |
| Ingress has no ADDRESS | `kubectl -n kube-system logs deploy/aws-load-balancer-controller` |
| Inventory restarts during startup | The JVM is slow under its CPU limit. Raise `probes.startupFailureThreshold` or `resources.limits.cpu`. |
| Pods `Pending` | `kubectl describe pod`. If capacity is short, set `node_desired_size = 3` and re-apply. |
| `verify-alerting.sh` gets no firing notification | `kubectl -n monitoring logs deploy/alert-sink` and `kubectl -n monitoring get secret alertmanager-kps-alertmanager -o jsonpath='{.data.alertmanager\.yaml}' \| base64 -d` to check the routing. |
| Empty CPU throttling panel | Check that the pods have CPU limits: `kubectl -n shop get pod -o jsonpath='{..resources.limits.cpu}'` |
| No Container Insights data / logs | `aws eks describe-addon --cluster-name demoeks --addon-name amazon-cloudwatch-observability` should be `ACTIVE`. Then `kubectl -n amazon-cloudwatch get pods` and the logs of `cloudwatch-agent` / `fluent-bit`. |
| No traces in X-Ray | `kubectl -n observability logs deploy/otel-collector`. Look for AccessDenied (IRSA) or a wrong region. |
| Traces show only one service | Both services must send to the collector. Check the `OTEL_*` env vars with `kubectl -n shop describe deploy`. |
| `terraform destroy` hangs on the VPC | An ALB still exists. Delete `orders-alb` in the EC2 console and retry. |

| Deploy job: `forbidden ... cannot create resource` | The scoped Role lacks that resource. Add it to `k8s/deployer-rbac.yaml` and `kubectl apply` it from your desktop (as admin). |
| Deploy job: `... is not a full 40-character SHA` | The `rollback_to_sha` input is abbreviated. Use `git log --format=%H`. |
| `build`/`deploy`: `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The `AWS_ROLE_ARN` variable is missing or wrong, the run isn't on `main`, or `app_github_repository` in the platform's `terraform.tfvars` doesn't match this repo exactly (case-sensitive). |
| Lab 6: trace found but no logs | Log ingestion lags; the script retries for 2 min. Check that `kubectl -n amazon-cloudwatch get pods` shows `fluent-bit` running. |
| OOM drill never OOMs | It needs POST traffic: ~3 orders/s × 1 MB fills 256 Mi in about 2 min. Raise `FAULT_MEMORY_LEAK_KB` or `--rps`. |
