# Lab 3: Provision the AWS environment with Terraform

**Build:** the infrastructure comes from your two Terraform repos:
- [`aws-eks-modules`](https://github.com/bkrrajmali/aws-eks-modules): reusable modules (`vpc`, `ecr`, `eks`, plus the new `irsa-role`, `eks-addon` and `github-actions-deploy-role`)
- [`terraform-aws-eks-platform`](https://github.com/bkrrajmali/terraform-aws-eks-platform): the root config. S3 state, applied by its own GitHub Actions workflow over OIDC. `apps.tf` adds what this app needs.

**You'll know it works when:** the two app ECR repos exist (immutable tags, scan on push, lifecycle policy), the EKS cluster is ACTIVE with Ready nodes,
and the app's deployment identity can only be used by **this repo's `main` branch**, and only to deploy into the `shop` namespace.

## What `apps.tf` adds to the platform (nothing existing changes)

| Resource | Module | Why |
|---|---|---|
| ECR `orders-api`, `inventory-api` (IMMUTABLE, scan on push, keep last 20) | `ecr` | image per service, tagged with the Git SHA |
| `metrics-server` add-on | `eks` (`addons` list) | feeds the orders-api HorizontalPodAutoscaler |
| IRSA `demoeks-alb-controller` | `irsa-role` | AWS Load Balancer Controller creates the ALB (official IAM policy in `policies/`) |
| IRSA `demoeks-otel-collector` | `irsa-role` | OTel Collector writes traces to X-Ray |
| IRSA `demoeks-cloudwatch-agent` + `amazon-cloudwatch-observability` add-on | `irsa-role`, `eks-addon` | Container Insights + container logs to CloudWatch; Application Signals auto-monitor off |
| Role `demoeks-app-deploy` + EKS access entry (group `shop-deployers`) | `github-actions-deploy-role` | this repo's GitHub Actions deploy identity |

## The deployment identity: GitHub Actions + OIDC (no stored keys)

```
eks-orders-platform workflow ──(1) token──▶ GitHub OIDC issuer
        │◀──────── JWT: sub = repo:bkrrajmali/eks-orders-platform:ref:refs/heads/main
        └─(2) AssumeRoleWithWebIdentity ──▶ AWS STS ──checks──▶ OIDC provider + trust policy of demoeks-app-deploy
        ◀──────── temporary credentials (1 hour)
        └─(3) push to ECR, helm upgrade ──▶ EKS access entry → group shop-deployers → Role in namespace "shop"
```

| Layer | Granted | Not granted |
|---|---|---|
| **Trust policy** | `AssumeRoleWithWebIdentity` when `aud=sts.amazonaws.com` **and** `sub=repo:bkrrajmali/eks-orders-platform:ref:refs/heads/main` exactly | other repos (including your platform repo), forks, PRs, other branches, IAM users |
| **AWS IAM** | `ecr:GetAuthorizationToken`; push/pull/describe on **only** `orders-api` and `inventory-api`; `eks:DescribeCluster` on **only** `demoeks` | anything else |
| **EKS access entry** | group `shop-deployers`, **no** access policy | cluster-admin |
| **Kubernetes RBAC** (`k8s/deployer-rbac.yaml`) | Role `helm-deployer` in `shop` | other namespaces, cluster-scoped objects, `exec` |

It reuses the account's existing GitHub OIDC provider, the same one your platform workflow uses (`create_github_oidc_provider = false`).

## Steps

1. **Modules first.** `terraform-aws-eks-platform` pulls modules from `aws-eks-modules` at `?ref=prod`, so the new modules must be on `prod` before the platform can plan:
   ```bash
   cd ~/aws-eks-modules
   git switch -c feature/eks-orders-platform
   git am ~/Downloads/aws-eks-modules.patch        # or copy the files in, then git add/commit
   git push -u origin feature/eks-orders-platform  # open a PR to prod and merge it
   ```
2. **Platform changes.** On a feature branch, apply the platform patch. In `terraform.tfvars`:
   - add **your** IAM user to `admin_principal_arns` so kubectl works from your desktop
   - check `app_github_repository = "bkrrajmali/eks-orders-platform"` (case-sensitive)
   ```bash
   cd ~/terraform-aws-eks-platform
   git switch -c feature/eks-orders-platform
   git am ~/Downloads/terraform-aws-eks-platform.patch
   # edit terraform.tfvars (admin_principal_arns), git commit --amend
   git push -u origin feature/eks-orders-platform
   ```
   The push runs **Validate + Plan**. Open the run's summary and read the plan. It should show **only additions** (~20 to add, 0 to destroy).
   If it says something will be replaced or destroyed, stop and check before you go on.
3. **Apply.** Merge the PR into `prod`, then go to **Actions → Terraform EKS → Run workflow** (branch `prod`, action `apply`). EKS takes about 15 min if it's new.
4. **Connect from your desktop** (Windows, in this repo's parent folder):
   ```bash
   cd ~/terraform-aws-eks-platform && terraform init -backend-config=backend.hcl   # read-only use: outputs
   terraform output
   aws eks update-kubeconfig --name demoeks --region us-east-1
   kubectl get nodes                                  # 3 Ready (1 system + 2 user)
   cd ~/eks-orders-platform
   kubectl apply -f k8s/deployer-rbac.yaml            # namespace shop + scoped Role/RoleBinding
   ./labs/lab3-terraform/verify.sh
   ```
   The scripts read outputs from `../terraform-aws-eks-platform`. If you cloned it somewhere else, set `PLATFORM_DIR`.

If the plan fails with `no matching IAM OpenID Connect Provider found` (`token.actions.githubusercontent.com`), your account doesn't have it yet.
Set `create_github_oidc_provider = true` in `terraform.tfvars`.

`verify.sh` checks:
- the ECR repos and the cluster add-ons
- the exact trust policy, and that **you** can't assume the deploy role (`AccessDenied`)
- the IAM policy's scope
- the access entry has no cluster-wide policy
- RBAC by impersonation (`kubectl auth can-i --as … --as-group shop-deployers`)

Then install the cluster add-ons (needed from lab 4 on):
```bash
./scripts/bootstrap-cluster.sh
```
