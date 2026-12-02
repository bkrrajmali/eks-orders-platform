#!/usr/bin/env bash
# Deletes everything. Order matters: the ALB is created by the in-cluster controller,
# not Terraform, so it must be removed first or `terraform destroy` hangs on the VPC.
#
#   ./scripts/teardown.sh                     # clean up the cluster, then print how to destroy the platform
#   ./scripts/teardown.sh --destroy-platform  # ...and also run `terraform destroy` in the platform repo
#
# The infrastructure belongs to terraform-aws-eks-platform. Its own "Terraform EKS"
# workflow (action=destroy) is the usual way to destroy it.
set -euo pipefail
DESTROY_PLATFORM=false
[ "${1:-}" = "--destroy-platform" ] && DESTROY_PLATFORM=true

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Infrastructure lives in the terraform-aws-eks-platform repo (S3 backend).
# Clone it next to this repo, run `terraform init -backend-config=backend.hcl` there once,
# or point PLATFORM_DIR at it. tf_out <name> prints one of its outputs.
PLATFORM_DIR="${PLATFORM_DIR:-$ROOT/../terraform-aws-eks-platform}"
tf_out() {
  local v
  if v=$(terraform -chdir="$PLATFORM_DIR" output -raw "$1" 2>/dev/null) && [ -n "$v" ]; then echo "$v"; return 0; fi
  echo "Terraform output '$1' not found in $PLATFORM_DIR (cloned? 'terraform init -backend-config=backend.hcl' run? applied?)" >&2
  return 1
}
REGION=$(tf_out region 2>/dev/null || echo "${AWS_REGION:-us-east-1}")
CLUSTER=$(tf_out cluster_name 2>/dev/null || echo "${CLUSTER:-demoeks}")

if aws eks describe-cluster --name "$CLUSTER" --region "$REGION" >/dev/null 2>&1; then
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null

  echo "==> Removing apps (deletes the ALB)"
  helm uninstall orders-api -n shop --wait 2>/dev/null || true
  helm uninstall inventory-api -n shop --wait 2>/dev/null || true

  echo "==> Waiting for the ALB to disappear"
  for i in $(seq 1 30); do
    if ! aws elbv2 describe-load-balancers --names orders-alb --region "$REGION" >/dev/null 2>&1; then
      echo "    ALB gone"; break
    fi
    sleep 10
  done

  echo "==> Removing platform add-ons"
  kubectl delete -f "$ROOT/observability/alertmanager/alert-sink.yaml" --ignore-not-found 2>/dev/null || true
  helm uninstall otel-collector -n observability 2>/dev/null || true
  helm uninstall kps -n monitoring 2>/dev/null || true
  helm uninstall aws-load-balancer-controller -n kube-system 2>/dev/null || true
else
  echo "==> Cluster $CLUSTER not found in $REGION; skipping Kubernetes cleanup"
fi

delete_log_groups() {
  echo "==> Deleting Container Insights log groups (created by the CloudWatch add-on, not Terraform)"
  for g in application dataplane host performance; do
    aws logs delete-log-group --log-group-name "/aws/containerinsights/$CLUSTER/$g" --region "$REGION" 2>/dev/null || true
  done
}

if [ "$DESTROY_PLATFORM" = true ]; then
  echo "==> terraform destroy in $PLATFORM_DIR"
  terraform -chdir="$PLATFORM_DIR" destroy
  delete_log_groups   # after destroy, so the add-on can't recreate them in between
  echo
  echo "Teardown finished. Audit the account for leftovers:"
  echo "  CLUSTER=$CLUSTER AWS_REGION=$REGION ./labs/lab9-teardown/verify.sh"
else
  echo
  echo "Cluster cleaned up (apps, ALB, add-ons). Now destroy the infrastructure, either:"
  echo "  a) GitHub -> terraform-aws-eks-platform -> Actions -> 'Terraform EKS' -> Run workflow"
  echo "     branch: prod, action: destroy, confirm_destroy: $CLUSTER"
  echo "  b) or from here:  ./scripts/teardown.sh --destroy-platform"
  echo
  echo "Afterwards, delete the Container Insights log groups and audit:"
  echo "  for g in application dataplane host performance; do aws logs delete-log-group --region $REGION --log-group-name /aws/containerinsights/$CLUSTER/\$g; done"
  echo "  CLUSTER=$CLUSTER AWS_REGION=$REGION ./labs/lab9-teardown/verify.sh"
fi
