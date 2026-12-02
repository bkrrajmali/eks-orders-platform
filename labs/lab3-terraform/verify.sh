#!/usr/bin/env bash
# Lab 3 check: ECR, EKS, and a scoped GitHub Actions deployment identity.
source "$(dirname "$0")/../lib.sh"
need terraform aws kubectl python3

REGION=$(tf_out region)
CLUSTER=$(tf_out cluster_name)
ROLE_ARN=$(tf_out app_deploy_role_arn)
ROLE=${ROLE_ARN##*/}
SUBJECT=$(tf_out app_deploy_allowed_subject)
export AWS_REGION=$REGION

step "ECR"
for repo in orders-api inventory-api; do
  r=$(aws ecr describe-repositories --repository-names "$repo" \
        --query 'repositories[0].[imageTagMutability,imageScanningConfiguration.scanOnPush]' --output text 2>/dev/null || true)
  [ -n "$r" ] && pass "$repo exists" || { fail "$repo missing"; continue; }
  [ "$(echo "$r" | awk '{print $1}')" = "IMMUTABLE" ] && pass "$repo tags are IMMUTABLE" || fail "$repo tags are mutable"
  [ "$(echo "$r" | awk '{print $2}')" = "True" ] && pass "$repo scans on push" || fail "$repo scan-on-push off"
  aws ecr get-lifecycle-policy --repository-name "$repo" >/dev/null 2>&1 && pass "$repo has a lifecycle policy" || fail "$repo has no lifecycle policy"
done

step "EKS"
status=$(aws eks describe-cluster --name "$CLUSTER" --query 'cluster.[status,version]' --output text 2>/dev/null || echo "MISSING")
[ "$(echo "$status" | awk '{print $1}')" = "ACTIVE" ] && pass "cluster $CLUSTER ACTIVE (Kubernetes $(echo "$status" | awk '{print $2}'))" || fail "cluster status: $status"
ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')
[ "$ready" -ge 2 ] && pass "$ready worker nodes Ready" || fail "only $ready nodes Ready"
for addon in vpc-cni coredns kube-proxy eks-pod-identity-agent metrics-server amazon-cloudwatch-observability; do
  s=$(aws eks describe-addon --cluster-name "$CLUSTER" --addon-name "$addon" --query addon.status --output text 2>/dev/null || echo MISSING)
  [ "$s" = "ACTIVE" ] && pass "add-on $addon ACTIVE" || fail "add-on $addon: $s"
done
check "IRSA OIDC provider registered" sh -c "aws iam list-open-id-connect-providers --output text | grep -q \"\$(aws eks describe-cluster --name $CLUSTER --query cluster.identity.oidc.issuer --output text | cut -d/ -f5)\""

step "CI identity: only GitHub Actions on your main branch can assume it"
trust=$(aws iam get-role --role-name "$ROLE" --query 'Role.AssumeRolePolicyDocument' --output json)
echo "$trust" | python3 -c '
import json,sys
st=json.load(sys.stdin)["Statement"]
ok=len(st)==1 and st[0]["Action"]=="sts:AssumeRoleWithWebIdentity" and "token.actions.githubusercontent.com" in st[0]["Principal"]["Federated"]
c=st[0].get("Condition",{}).get("StringEquals",{})
ok=ok and c.get("token.actions.githubusercontent.com:aud")=="sts.amazonaws.com" and c.get("token.actions.githubusercontent.com:sub")==sys.argv[1]
sys.exit(0 if ok else 1)' "$SUBJECT" && pass "trust policy: GitHub OIDC only, aud=sts.amazonaws.com, sub=$SUBJECT (exact, no wildcard)" \
  || fail "trust policy is broader than expected"
if out=$(aws sts assume-role --role-arn "$ROLE_ARN" --role-session-name lab3-check 2>&1); then
  fail "your own IAM user could assume the CI role!"
else
  echo "$out" | grep -q AccessDenied && pass "your IAM user cannot assume the CI role (AccessDenied)" || fail "unexpected: $out"
fi

step "CI identity: AWS IAM is least-privilege"
managed=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text)
info "managed policies: ${managed:-none}"
echo "$managed" | grep -qE 'AdministratorAccess|PowerUser|FullAccess' && fail "broad managed policy attached" || pass "no admin/PowerUser/FullAccess managed policies"
doc=$(aws iam get-role-policy --role-name "$ROLE" --policy-name ecr-push-eks-describe --query PolicyDocument --output json 2>/dev/null || echo '{}')
echo "$doc" | python3 -c '
import json,sys
d=json.load(sys.stdin); st=d.get("Statement",[])
push=[s for s in st if "ecr:PutImage" in s.get("Action",[])]
ok = push and all(r.endswith(("/orders-api","/inventory-api")) for r in push[0]["Resource"])
ok = ok and all(s["Resource"]!="*" for s in st if s.get("Sid")!="EcrLogin")
sys.exit(0 if ok else 1)' && pass "ECR push limited to the 2 project repos; only GetAuthorizationToken uses *" || fail "inline policy is broader than expected"

step "CI identity: EKS access entry is not cluster-admin"
groups=$(aws eks describe-access-entry --cluster-name "$CLUSTER" --principal-arn "$ROLE_ARN" \
          --query 'accessEntry.kubernetesGroups' --output text 2>/dev/null || echo MISSING)
[ "$groups" = "shop-deployers" ] && pass "access entry maps the CI role -> group shop-deployers" || fail "access entry groups: $groups"
pols=$(aws eks list-associated-access-policies --cluster-name "$CLUSTER" --principal-arn "$ROLE_ARN" \
        --query 'associatedAccessPolicies[].policyArn' --output text 2>/dev/null || echo ERROR)
[ -z "$pols" ] && pass "no EKS access policies associated (no cluster-wide rights)" || fail "access policies attached: $pols"

step "CI identity: Kubernetes RBAC (impersonating group shop-deployers)"
can() { kubectl auth can-i "$@" --as=github-actions --as-group=shop-deployers 2>/dev/null || true; }
expect() { local want="$1"; shift; got=$(can "$@"); [ "$got" = "$want" ] && pass "can-i $* -> $got" || fail "can-i $* -> $got (expected $want)"; }
expect yes create deployments.apps -n shop
expect yes update deployments.apps -n shop
expect yes create secrets -n shop
expect yes create ingresses.networking.k8s.io -n shop
expect yes create servicemonitors.monitoring.coreos.com -n shop
expect yes get pods -n shop
expect no  create pods --subresource=exec -n shop
expect no  create deployments.apps -n kube-system
expect no  get secrets -n monitoring
expect no  create namespaces
expect no  create clusterrolebindings.rbac.authorization.k8s.io
expect no  list nodes

summary
