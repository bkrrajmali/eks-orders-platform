# eks-orders-platform: application code + CI/CD

Two microservices. An order goes Orders → Inventory.

| Repo | Holds |
|---|---|
| **eks-orders-platform** (this) | the services' code, Dockerfiles, and one CI/CD pipeline per service |
| [eks-orders-deploy](https://github.com/bkrrajmali/eks-orders-deploy) | Helm chart, per-service values, namespace RBAC |
| [terraform-aws-eks-platform](https://github.com/bkrrajmali/terraform-aws-eks-platform) | AWS infrastructure: VPC, EKS, ECR, IAM (incl. this repo's deploy role) |

| Service | Stack | Port | Folder |
|---|---|---|---|
| **orders-api** | Python 3.12, FastAPI | 8000 | `apps/orders-api` |
| **inventory-api** | Java 21, Spring Boot 3.4 | 8080 | `apps/inventory-api` |

## API

| Orders API | Inventory API |
|---|---|
| `GET /healthz` | `GET /actuator/health/{liveness,readiness}` |
| `GET /orders`, `GET /orders/{id}` | `GET /inventory`, `GET /inventory/{sku}` |
| `POST /orders` `{"sku":"SKU-1001","quantity":2}` | `POST /inventory/{sku}/reserve` `{"quantity":2}` |
| `GET /metrics` (Prometheus) | `GET /actuator/prometheus` |

`POST /orders` reserves stock in Inventory and returns `201`. It returns `404` for an unknown SKU, `409` when out of stock,
`502` when Inventory errors, and `503` when Inventory is unreachable. Seeded SKUs are `SKU-1001` … `SKU-1005`.

## Run both locally

```bash
docker compose up --build
curl -X POST localhost:8000/orders -H 'Content-Type: application/json' -d '{"sku":"SKU-1001","quantity":2}'
curl localhost:8080/inventory
```

## Test

```bash
# Orders API (Python): lint + unit tests + coverage
cd apps/orders-api
pip install -r requirements.txt -r requirements-dev.txt
ruff check . && pytest -q --cov=app --cov-fail-under=80

# Inventory API (Java): compile + JUnit
cd apps/inventory-api
mvn -B verify

# or, with only Docker installed
docker build --target test  apps/orders-api
docker build --target build apps/inventory-api
```

## CI/CD (`.github/workflows`)

One pipeline per service. The stages are defined once in `_service-pipeline.yml`.

| Stage | Runs on | What it does |
|---|---|---|
| 1 · Build & unit test | PRs + main | Orders: `ruff` + `pytest` (coverage ≥ 80%). Inventory: `mvn verify` |
| 2 · Docker image + scan | PRs + main | build the image, Trivy scan (fails on fixable CRITICAL); on main, push `<service>:<git-sha>` to ECR |
| 3 · Deploy | main | check out **eks-orders-deploy**, `helm upgrade` this service only |
| 4 · Smoke test | main | running tag == SHA; `POST /orders` through the ALB |

- Each pipeline runs only when its own `apps/<service>/**` or workflow files change.
- To roll back: **Actions → <service> → Run workflow → `rollback_to_sha`**.
- Repo settings, under **Settings → Secrets and variables → Actions**:
  - variable `AWS_ROLE_ARN` = `terraform output -raw app_deploy_role_arn` from terraform-aws-eks-platform
  - optional variables: `AWS_REGION`, `CLUSTER_NAME`, `DEPLOY_REPO`, `DEPLOY_REF`
  - secret `DEPLOY_REPO_TOKEN`, only if eks-orders-deploy is private

## What's built in

- **Metrics:** Prometheus format on `/metrics` and `/actuator/prometheus`
- **Logs:** one JSON object per line, carrying `trace_id` / `xray_trace_id`
- **Traces:** OpenTelemetry. Python uses the SDK; Java uses the ADOT agent baked into the image. Traces only export when `OTEL_EXPORTER_OTLP_ENDPOINT` is set.
- **Fault switches** for drills (env vars):
  - Inventory: `FAULT_LATENCY_MS`, `FAULT_ERROR_RATE`, `FAULT_CPU_BURN_MS`
  - Orders: `FAULT_MEMORY_LEAK_KB`
