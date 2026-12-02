#!/usr/bin/env bash
# Lab 4 check, per service: the running image is an immutable, Git-SHA-tagged image in ECR,
# deployed by its pipeline, and the end-to-end smoke test passes.
# Each service has its own pipeline, so the two may run DIFFERENT commits.
# Usage: ./verify.sh
source "$(dirname "$0")/../lib.sh"
need terraform aws kubectl helm git curl python3

REGION=$(tf_out region); CLUSTER=$(tf_out cluster_name)
export AWS_REGION=$REGION
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
git -C "$ROOT" fetch -q origin 2>/dev/null || true

for svc in inventory-api orders-api; do
  step "$svc"
  img=$(kubectl -n shop get deploy "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [ -n "$img" ] || { fail "$svc is not deployed (run its pipeline: Actions -> $svc -> Run workflow)"; continue; }
  SHA=${img##*:}

  [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] && pass "running tag is a full Git SHA: $SHA" || { fail "running tag '$SHA' is not a 40-char SHA"; continue; }
  if git -C "$ROOT" cat-file -e "$SHA^{commit}" 2>/dev/null; then
    pass "commit exists: $(git -C "$ROOT" log -1 --format='%h %s (%cr)' "$SHA")"
  else
    warn "commit $SHA not in your local clone (git pull first?)"
  fi

  d=$(aws ecr describe-images --repository-name "$svc" --image-ids imageTag="$SHA" \
        --query 'imageDetails[0].[imageDigest,imagePushedAt]' --output text 2>/dev/null || true)
  [ -n "$d" ] && pass "in ECR: pushed $(echo "$d" | awk '{print $2}'), digest $(echo "$d" | awk '{print substr($1,1,19)}')…" \
              || fail "no $svc image tagged $SHA in ECR"
  m=$(aws ecr describe-repositories --repository-names "$svc" --query 'repositories[0].imageTagMutability' --output text)
  [ "$m" = "IMMUTABLE" ] && pass "repo tags are IMMUTABLE" || fail "repo is $m"

  want=$(kubectl -n shop get deploy "$svc" -o jsonpath='{.spec.replicas}')
  upd=$(kubectl -n shop get deploy "$svc" -o jsonpath='{.status.updatedReplicas}')
  rdy=$(kubectl -n shop get deploy "$svc" -o jsonpath='{.status.readyReplicas}')
  [ "$want" = "$upd" ] && [ "$want" = "$rdy" ] && pass "rollout complete ($rdy/$want ready, all updated)" || fail "updated=$upd ready=$rdy want=$want"
  desc=$(helm -n shop history "$svc" --max 1 -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["description"])')
  [[ "$desc" == *"$SHA"* ]] && pass "deployed by the pipeline: \"$desc\"" || warn "latest Helm revision: \"$desc\" (deployed outside the pipeline?)"

  # Immutability proof: try to point this SHA's tag at another image in the same repo
  other=$(aws ecr describe-images --repository-name "$svc" \
            --query "imageDetails[?!contains(imageTags || \`[]\`, '$SHA')] | [0].imageDigest" --output text 2>/dev/null || true)
  if [ -z "$other" ] || [ "$other" = "None" ]; then
    warn "only one image in $svc; after a second build this also proves ECR rejects tag overwrites"
  else
    manifest=$(aws ecr batch-get-image --repository-name "$svc" --image-ids imageDigest="$other" \
                 --query 'images[0].imageManifest' --output text)
    if out=$(aws ecr put-image --repository-name "$svc" --image-tag "$SHA" --image-manifest "$manifest" 2>&1); then
      fail "ECR accepted an overwrite of $svc:$SHA!"
    else
      echo "$out" | grep -q ImageTagAlreadyExists && pass "tag overwrite rejected: ImageTagAlreadyExistsException" \
                                                   || fail "unexpected error: $out"
    fi
  fi
done

step "Smoke test through the ALB (Orders -> Inventory)"
HOST=$(kubectl -n shop get ingress orders-api -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
[ -n "$HOST" ] && pass "ALB http://$HOST" || fail "orders-api ingress has no ALB hostname"
code=$(curl -s -o /dev/null -w '%{http_code}' "http://$HOST/healthz")
[ "$code" = "200" ] && pass "GET /healthz -> 200" || fail "GET /healthz -> $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://$HOST/orders" -H 'Content-Type: application/json' -d '{"sku":"SKU-1001","quantity":1}')
[ "$code" = "201" ] && pass "POST /orders -> 201 (Orders -> Inventory path works)" || fail "POST /orders -> $code"

summary
