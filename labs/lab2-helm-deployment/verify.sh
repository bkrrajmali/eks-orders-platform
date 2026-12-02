#!/usr/bin/env bash
# Lab 2 check on a local kind cluster: readiness, resource requests, zero-error rolling update.
# Usage: ./verify.sh [--cleanup]
source "$(dirname "$0")/../lib.sh"
need docker kind kubectl helm

CLUSTER=shop-lab2
NS=shop
CTX="kind-$CLUSTER"

if [ "${1:-}" = "--cleanup" ]; then kind delete cluster --name "$CLUSTER"; exit 0; fi

step "kind cluster"
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --wait 120s
kubectl config use-context "$CTX" >/dev/null
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
pass "cluster $CLUSTER ready"

step "Build images and load them into kind"
for svc in orders-api inventory-api; do
  docker build -q --target runtime -t "$svc:lab2-v1" "$ROOT/apps/$svc" >/dev/null
  docker tag "$svc:lab2-v1" "$svc:lab2-v2"      # same bits, new tag -> triggers a rollout later
  kind load docker-image --name "$CLUSTER" "$svc:lab2-v1" "$svc:lab2-v2" >/dev/null
  pass "$svc image built and loaded"
done

COMMON=(--set metrics.enabled=false --set ingress.enabled=false --set autoscaling.enabled=false
        --set image.pullPolicy=Never --wait --timeout 6m)

step "Install with Helm"
helm upgrade --install inventory-api "$ROOT/helm/microservice" -n "$NS" -f "$ROOT/helm/values/inventory-api.yaml" \
  --set image.repository=inventory-api --set image.tag=lab2-v1 --set env.OTEL_JAVAAGENT_ENABLED=false "${COMMON[@]}" >/dev/null
helm upgrade --install orders-api "$ROOT/helm/microservice" -n "$NS" -f "$ROOT/helm/values/orders-api.yaml" \
  --set image.repository=orders-api --set image.tag=lab2-v1 --set env.OTEL_EXPORTER_OTLP_ENDPOINT= "${COMMON[@]}" >/dev/null
pass "both releases installed (helm --wait succeeded)"

jp() { kubectl -n "$NS" get deploy "$1" -o jsonpath="$2"; }

step "Readiness"
for svc in inventory-api orders-api; do
  want=$(jp "$svc" '{.spec.replicas}'); ready=$(jp "$svc" '{.status.readyReplicas}')
  [ "$want" = "$ready" ] && pass "$svc: $ready/$want replicas Ready" || fail "$svc: ${ready:-0}/$want Ready"
  path=$(jp "$svc" '{.spec.template.spec.containers[0].readinessProbe.httpGet.path}')
  [ -n "$path" ] && pass "$svc: readinessProbe on $path" || fail "$svc: no readinessProbe"
  [ -n "$(jp "$svc" '{.spec.template.spec.containers[0].startupProbe.httpGet.path}')" ] && pass "$svc: startupProbe set" || fail "$svc: no startupProbe"
done
check "orders-api Service has ready endpoints" sh -c "kubectl -n $NS get endpoints orders-api -o jsonpath='{.subsets[0].addresses[0].ip}' | grep -q ."

step "Resource requests and limits"
for svc in inventory-api orders-api; do
  r=$(jp "$svc" '{.spec.template.spec.containers[0].resources}')
  for k in requests.cpu requests.memory limits.cpu limits.memory; do
    v=$(echo "$r" | python3 -c "import json,sys; d=json.load(sys.stdin); a,b='$k'.split('.'); print(d.get(a,{}).get(b,''))")
    [ -n "$v" ] && pass "$svc: $k = $v" || fail "$svc: $k missing"
  done
done

step "Rolling update strategy"
for svc in inventory-api orders-api; do
  s=$(jp "$svc" '{.spec.strategy.type} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} maxSurge={.spec.strategy.rollingUpdate.maxSurge}')
  [ "$s" = "RollingUpdate maxUnavailable=0 maxSurge=1" ] && pass "$svc: $s" || fail "$svc: $s"
done

step "Rolling update under load (orders-api lab2-v1 -> lab2-v2)"
kubectl -n "$NS" delete pod rollprobe --ignore-not-found >/dev/null
kubectl -n "$NS" run rollprobe --image=curlimages/curl --restart=Never --command -- sh -c \
  'while true; do echo "$(date +%H:%M:%S) $(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://orders-api/healthz)"; sleep 0.2; done' >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/rollprobe --timeout=90s >/dev/null
sleep 3
old_rs=$(kubectl -n "$NS" get rs -l app.kubernetes.io/instance=orders-api -o jsonpath='{.items[?(@.status.replicas>0)].metadata.name}')
helm upgrade orders-api "$ROOT/helm/microservice" -n "$NS" --reuse-values --set image.tag=lab2-v2 --wait --timeout 6m >/dev/null
kubectl -n "$NS" rollout status deploy/orders-api --timeout=180s >/dev/null && pass "rollout completed"
sleep 8
new_image=$(jp orders-api '{.spec.template.spec.containers[0].image}')
[ "$new_image" = "orders-api:lab2-v2" ] && pass "deployment now runs $new_image" || fail "image is $new_image"
new_rs=$(kubectl -n "$NS" get rs -l app.kubernetes.io/instance=orders-api -o jsonpath='{.items[?(@.status.replicas>0)].metadata.name}')
[ "$old_rs" != "$new_rs" ] && pass "pods moved to a new ReplicaSet ($old_rs -> $new_rs)" || fail "ReplicaSet did not change"

LOG=$(kubectl -n "$NS" logs rollprobe)
total=$(echo "$LOG" | wc -l | tr -d ' ')
bad=$(echo "$LOG" | awk '$2 != "200"' | wc -l | tr -d ' ')
[ "$bad" -eq 0 ] && pass "0 of $total requests failed during the rolling update" \
                 || fail "$bad of $total requests failed during the rolling update: $(echo "$LOG" | awk '$2!="200"' | head -3 | tr '\n' ' ')"
kubectl -n "$NS" delete pod rollprobe --wait=false >/dev/null
info "helm history:"; helm -n "$NS" history orders-api | sed 's/^/       /'

summary
