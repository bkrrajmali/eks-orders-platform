# Lab 2: Package the API and define the EKS deployment with Helm

**Build:** container images for both services, and one Helm chart (`helm/microservice`) that deploys either of them.
**You'll know it works when:** pods only receive traffic once they're **ready**, every container has **resource requests** (and limits),
and a **rolling update** replaces every pod with zero failed requests.

Runs on a local [kind](https://kind.sigs.k8s.io/) cluster, so it costs nothing. The same chart deploys to EKS in lab 4.

## The chart

```
helm/microservice/
  templates/deployment.yaml      probes, resources, rolling-update strategy, preStop, security context
  templates/service.yaml         ClusterIP on port 80 -> named port "http"
  templates/ingress.yaml         ALB ingress (orders-api only)
  templates/servicemonitor.yaml  Prometheus scrape config (lab 5)
  templates/hpa.yaml             CPU autoscaling (orders-api)
helm/values/orders-api.yaml      per-service overrides
helm/values/inventory-api.yaml
```

| Requirement | How the chart does it |
|---|---|
| Readiness | `readinessProbe`: Orders `/healthz`, Inventory `/actuator/health/readiness`. A `startupProbe` gives the JVM up to 3 min before liveness kicks in. |
| Resource requests | `resources.requests` (cpu/memory) for scheduling; `limits` cap memory (OOM) and CPU (throttling) |
| Safe rolling update | `maxUnavailable: 0`, `maxSurge: 1`: a new pod must be Ready before an old one is removed |
| No dropped requests on shutdown | `preStop: sleep 5` so endpoints/ALB stop routing before the process gets SIGTERM |

## Steps

Prerequisites: Docker, [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation), kubectl, Helm 3.

```bash
helm lint helm/microservice -f helm/values/orders-api.yaml --set image.repository=x
helm template orders-api helm/microservice -f helm/values/orders-api.yaml --set image.repository=x | less

./labs/lab2-helm-deployment/verify.sh            # creates kind cluster "shop-lab2", builds, deploys, tests
./labs/lab2-helm-deployment/verify.sh --cleanup  # delete the kind cluster afterwards
```

The verifier:
1. builds both images and loads them into kind
2. installs both releases. ServiceMonitor, Ingress and HPA are turned off because kind has no Prometheus Operator, ALB or metrics-server.
3. checks readiness, probes, requests/limits and the rolling-update strategy
4. starts an in-cluster pod that calls `orders-api` every 200 ms, upgrades `orders-api` to a new image tag,
   waits for the rollout, and counts non-200 responses during it

## Try it yourself

```bash
kubectl -n shop get pods -w                                    # in one terminal
helm -n shop upgrade orders-api helm/microservice --reuse-values --set podAnnotations.restartedAt="$(date +%s)"
kubectl -n shop rollout history deploy/orders-api
helm -n shop history orders-api
helm -n shop rollback orders-api 1
```
Then break readiness on purpose with `--set probes.readinessPath=/nope`.
The rollout stalls and old pods keep serving, because `maxUnavailable: 0`. Fix it with `helm rollback`.
