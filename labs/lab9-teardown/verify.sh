#!/usr/bin/env bash
# Lab 9 check: after teardown, nothing project-owned is left (and nothing is still billing).
# Terraform outputs are gone by now, so names come from env vars (defaults match
# terraform-aws-eks-platform/terraform.tfvars, whose tags are { project = "demoeks" }):
#   TAG_KEY=project TAG_VALUE=demoeks CLUSTER=demoeks AWS_REGION=us-east-1 ./verify.sh
source "$(dirname "$0")/../lib.sh"
need aws python3

TAG_KEY="${TAG_KEY:-project}"
TAG_VALUE="${TAG_VALUE:-demoeks}"
CLUSTER="${CLUSTER:-demoeks}"
PLATFORM_DIR="${PLATFORM_DIR:-$ROOT/../terraform-aws-eks-platform}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
info "tag $TAG_KEY=$TAG_VALUE cluster=$CLUSTER region=$AWS_REGION account=$(aws sts get-caller-identity --query Account --output text)"

none() { # none "description" <output>: PASS if output empty
  local d="$1" out="$2"
  if [ -z "$(echo "$out" | tr -d '[:space:]')" ] || [ "$out" = "None" ]; then pass "$d"
  else fail "$d: $(echo "$out" | tr '\t\n' '  ' | head -c 300)"; fi
}

step "Terraform state (terraform-aws-eks-platform)"
if [ -d "$PLATFORM_DIR/.terraform" ]; then
  n=$(terraform -chdir="$PLATFORM_DIR" state list 2>/dev/null | grep -vc '^data\.' || true)
  [ "$n" -eq 0 ] && pass "platform state is empty" || fail "platform state still tracks $n resources (destroy it first)"
else
  warn "$PLATFORM_DIR not initialised here; skipping the state check"
fi

step "Compute and Kubernetes"
none "EKS cluster $CLUSTER deleted" "$(aws eks list-clusters --query "clusters[?@=='$CLUSTER']" --output text)"
none "no EC2 instances tagged $TAG_KEY=$TAG_VALUE (worker nodes)" \
  "$(aws ec2 describe-instances --filters "Name=tag:$TAG_KEY,Values=$TAG_VALUE" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text)"
none "no EC2 instances tagged for the cluster" \
  "$(aws ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$CLUSTER" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text)"
none "no leftover EBS volumes for the cluster" \
  "$(aws ec2 describe-volumes --filters "Name=tag-key,Values=kubernetes.io/cluster/$CLUSTER" --query 'Volumes[].VolumeId' --output text)"

step "Load balancers (created by the in-cluster controller, not Terraform)"
lbs=$(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text)
leftover=""
for arn in $lbs; do
  tags=$(aws elbv2 describe-tags --resource-arns "$arn" --query 'TagDescriptions[0].Tags' --output json)
  echo "$tags" | python3 -c "
import json,sys
t={x['Key']:x['Value'] for x in json.load(sys.stdin)}
sys.exit(0 if t.get('elbv2.k8s.aws/cluster')=='$CLUSTER' or t.get('$TAG_KEY')=='$TAG_VALUE' else 1)" && leftover="$leftover ${arn##*/loadbalancer/}"
done
none "no ALB/NLB owned by $CLUSTER (incl. orders-alb)" "$leftover"
none "no k8s target groups for $CLUSTER" \
  "$(aws elbv2 describe-target-groups --query "TargetGroups[?starts_with(TargetGroupName, 'k8s-shop-')].TargetGroupName" --output text)"

step "Networking (NAT gateways and Elastic IPs bill hourly)"
none "no NAT gateways for $TAG_KEY=$TAG_VALUE" \
  "$(aws ec2 describe-nat-gateways --filter "Name=tag:$TAG_KEY,Values=$TAG_VALUE" "Name=state,Values=pending,available,deleting" --query 'NatGateways[].[NatGatewayId,State]' --output text)"
none "no Elastic IPs tagged $TAG_KEY=$TAG_VALUE" \
  "$(aws ec2 describe-addresses --filters "Name=tag:$TAG_KEY,Values=$TAG_VALUE" --query 'Addresses[].PublicIp' --output text)"
none "no VPC tagged $TAG_KEY=$TAG_VALUE" \
  "$(aws ec2 describe-vpcs --filters "Name=tag:$TAG_KEY,Values=$TAG_VALUE" --query 'Vpcs[].VpcId' --output text)"
none "no security groups left by the ALB controller" \
  "$(aws ec2 describe-security-groups --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$CLUSTER" --query 'SecurityGroups[].GroupId' --output text)"

step "Container registry"
for repo in orders-api inventory-api; do
  none "ECR repo $repo deleted" "$(aws ecr describe-repositories --query "repositories[?repositoryName=='$repo'].repositoryName" --output text)"
done

step "Telemetry"
none "no Container Insights log groups" \
  "$(aws logs describe-log-groups --log-group-name-prefix "/aws/containerinsights/$CLUSTER" --query 'logGroups[].logGroupName' --output text)"
none "no EKS control-plane log group" \
  "$(aws logs describe-log-groups --log-group-name-prefix "/aws/eks/$CLUSTER" --query 'logGroups[].logGroupName' --output text)"
info "X-Ray traces can't be deleted; they expire after 30 days and cost nothing to keep."
info "Container Insights metrics stop when the agent is gone; CloudWatch metrics age out automatically."

step "IAM and KMS"
none "no IAM roles named $CLUSTER-* (cluster, nodes, IRSA, app deploy)" \
  "$(aws iam list-roles --query "Roles[?starts_with(RoleName, '$CLUSTER-')].RoleName" --output text)"
none "no customer-managed IAM policies from this project" \
  "$(aws iam list-policies --scope Local --query "Policies[?starts_with(PolicyName, '$CLUSTER')].PolicyName" --output text)"
oidc=""
for arn in $(aws iam list-open-id-connect-providers --query 'OpenIDConnectProviderList[].Arn' --output text); do
  aws iam list-open-id-connect-provider-tags --open-id-connect-provider-arn "$arn" --query "Tags[?Key=='$TAG_KEY' && Value=='$TAG_VALUE']" --output text | grep -q . && oidc="$oidc $arn"
done
none "no cluster OIDC provider left (the shared GitHub provider is not checked)" "$oidc"

step "Catch-all: anything still tagged $TAG_KEY=$TAG_VALUE"
arns=$(aws resourcegroupstaggingapi get-resources --tag-filters "Key=$TAG_KEY,Values=$TAG_VALUE" --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n')
real=""
for arn in $arns; do
  case "$arn" in
    arn:aws:kms:*)
      st=$(aws kms describe-key --key-id "$arn" --query KeyMetadata.KeyState --output text 2>/dev/null || echo Gone)
      [ "$st" = "PendingDeletion" ] || [ "$st" = "Gone" ] && { info "KMS key ${arn##*/} is $st (deleted after the waiting period, OK)"; continue; } ;;
  esac
  real="$real $arn"
done
none "no other tagged resources" "$real"
info "(The tagging API can list just-deleted resources for a few minutes. Re-run if something here was deleted moments ago.)"

summary
