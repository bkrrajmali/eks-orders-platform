#!/usr/bin/env bash
# Installs the platform add-ons onto the EKS cluster created by Terraform:
#   AWS Load Balancer Controller, kube-prometheus-stack (+ alert rules, dashboard),
#   Alertmanager test receiver, OpenTelemetry Collector -> X-Ray.
# CloudWatch Logs + Container Insights come from the EKS add-on Terraform installs.
#
# Usage:  ./scripts/bootstrap-cluster.sh
# Optional env: GRAFANA_ADMIN_PASSWORD, SLACK_WEBHOOK_URL, SLACK_CHANNEL
set -euo pipefail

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
OBS="$ROOT/observability"

REGION=$(tf_out region)
CLUSTER=$(tf_out cluster_name)
VPC_ID=$(tf_out vpc_id)
ALB_ROLE=$(tf_out alb_controller_role_arn)
OTEL_ROLE=$(tf_out otel_collector_role_arn)

echo "==> Cluster $CLUSTER in $REGION"
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION"
kubectl get nodes

echo "==> Helm repositories"
helm repo add eks https://aws.github.io/eks-charts >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts >/dev/null
helm repo update >/dev/null

echo "==> 1/3 AWS Load Balancer Controller"
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --set clusterName="$CLUSTER" \
  --set region="$REGION" \
  --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="$ALB_ROLE" \
  --wait --timeout 5m

echo "==> 2/3 kube-prometheus-stack"
GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-$(openssl rand -base64 18 | tr -d '/+=')}"
extra_values=()
if [[ -n "${SLACK_WEBHOOK_URL:-}" ]]; then
  export SLACK_WEBHOOK_URL SLACK_CHANNEL="${SLACK_CHANNEL:-#alerts}"
  envsubst '$SLACK_WEBHOOK_URL $SLACK_CHANNEL' < "$OBS/prometheus/alertmanager-slack.yaml" > /tmp/alertmanager-slack.yaml
  extra_values=(-f /tmp/alertmanager-slack.yaml)
  echo "    Slack alerts -> $SLACK_CHANNEL"
fi
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  -f "$OBS/prometheus/kube-prometheus-stack-values.yaml" \
  ${extra_values[@]+"${extra_values[@]}"} \
  --set grafana.adminPassword="$GRAFANA_ADMIN_PASSWORD" \
  --wait --timeout 10m

kubectl apply -f "$OBS/alertmanager/alert-sink.yaml"
kubectl -n monitoring rollout status deploy/alert-sink --timeout=120s
kubectl apply -f "$OBS/prometheus/alert-rules.yaml"
kubectl apply -f "$OBS/prometheus/slo-rules.yaml"
kubectl -n monitoring create configmap shop-dashboards \
  --from-file="$OBS/grafana/shop-dashboard.json" \
  --from-file="$OBS/grafana/slo-dashboard.json" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring label configmap shop-dashboards grafana_dashboard=1 --overwrite

echo "==> 3/3 OpenTelemetry Collector -> AWS X-Ray"
helm upgrade --install otel-collector open-telemetry/opentelemetry-collector \
  --namespace observability --create-namespace \
  -f "$OBS/otel/otel-collector-values.yaml" \
  --set config.exporters.awsxray.region="$REGION" \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="$OTEL_ROLE" \
  --wait --timeout 5m

echo "==> CloudWatch Observability add-on status"
aws eks describe-addon --cluster-name "$CLUSTER" --addon-name amazon-cloudwatch-observability \
  --region "$REGION" --query 'addon.status' --output text
kubectl -n amazon-cloudwatch get pods

# App namespace + the scoped RBAC the GitHub Actions identity is bound to (lab 3)
kubectl apply -f "$ROOT/k8s/deployer-rbac.yaml"

cat <<EOF

Platform ready.
  Grafana:       kubectl -n monitoring port-forward svc/kps-grafana 3000:80   -> http://localhost:3000
                 user: admin   password: $GRAFANA_ADMIN_PASSWORD
  Prometheus:    kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090
  Alertmanager:  kubectl -n monitoring port-forward svc/kps-alertmanager 9093:9093
  Alert test:    ./scripts/verify-alerting.sh   (receiver logs: kubectl -n monitoring logs -f deploy/alert-sink)
  Logs:          CloudWatch log group /aws/containerinsights/$CLUSTER/application
  Infra health:  CloudWatch console -> Container Insights
  Traces:        X-Ray console -> Trace Map (region $REGION)

Next: Actions -> inventory-api -> Run workflow, then Actions -> orders-api -> Run workflow (or push to main).
EOF
