# Lab 4: CI/CD pipelines with GitHub Actions (one per service)

**Build:** two pipelines, `orders-api` and `inventory-api`, that share their stages from one reusable workflow.
**You'll know it works when:** a commit that changes a service produces an **immutable image tagged with its full Git SHA** in that service's ECR repo,
that exact tag is what's running in EKS, and the smoke test through the ALB passes.

## Files

```
.github/workflows/
  orders-api.yml          triggers + inputs for orders-api   (language: python)
  inventory-api.yml       triggers + inputs for inventory-api (language: java)
  _service-pipeline.yml   the 4 stages, written once (workflow_call)
```

Each service's pipeline runs only when something it uses changes: `apps/<service>/**`, `helm/values/<service>.yaml`,
the shared chart `helm/microservice/**`, or the workflow files. Change only the Java code, and only `inventory-api` runs.

## Stages

| # | Stage | Runs on | Orders API (Python) | Inventory API (Java) | Fails if |
|---|---|---|---|---|---|
| 1 | **Build & unit test** | PRs + main | `ruff` lint, `pytest` with coverage (minimum 80%) | `mvn verify` (compile + JUnit) | lint error, a test fails, coverage < 80% |
| 2 | **Docker image + scan** | PRs + main | build the `runtime` image (BuildKit cache), Trivy scan; **on main**, push `orders-api:<sha>` to ECR | same, with `SKIP_TESTS=true` because stage 1 already ran them | a CRITICAL vulnerability with a fix available |
| 3 | **Deploy** | main only | `helm upgrade --install orders-api … --wait --atomic` | `helm upgrade --install inventory-api …` | rollout not healthy within 8 min (Helm rolls back automatically) |
| 4 | **Smoke test** | main only | running tag == SHA; `GET /healthz` + `POST /orders` through the ALB | running tag == SHA; `POST /orders` through the ALB (exercises Inventory) | any check fails |

- **Pull requests** run stages 1–2 only, with **no AWS access** (the deploy role trusts `main` alone). The PR shows whether the code builds, passes and scans clean.
- **Test reports** (JUnit XML / Surefire) are uploaded as run artifacts. The **Trivy table** of HIGH and CRITICAL findings appears in the run summary.
- **Immutable tags:** if `<service>:<sha>` is already in ECR (for example on a re-run), stage 2 reuses it instead of building again.
- **Concurrency:** one deploy per service at a time, and the two services can deploy in parallel.

## Steps

1. **Create the GitHub repo and push** (from `D:\eks-orders-platform`):
   ```bash
   git init -b main && git add . && git commit -m "Initial commit"
   # on github.com create an EMPTY repo named exactly eks-orders-platform (the deploy role trusts that name)
   git remote add origin https://github.com/bkrrajmali/eks-orders-platform.git
   git push -u origin main
   ```
   Both pipelines start. Stages 1–2 work straight away. Until the platform is applied and `AWS_ROLE_ARN` is set, stage 2's ECR login fails on `main`, which is expected.
2. **Set the role ARN.** On GitHub, go to **Settings → Secrets and variables → Actions → Variables → New repository variable**:
   - `AWS_ROLE_ARN` = `terraform -chdir=../terraform-aws-eks-platform output -raw app_deploy_role_arn`
   - only if you changed them in the platform: `AWS_REGION`, `CLUSTER_NAME`
3. **Deploy Inventory first, then Orders.** Orders calls Inventory, and the ALB belongs to Orders:
   **Actions → inventory-api → Run workflow** (branch `main`), wait for it to go green, then **Actions → orders-api → Run workflow**.
   After that, a normal push deploys only the service it touches.
4. **Verify from your desktop:**
   ```bash
   ./labs/lab4-github-actions-pipeline/verify.sh
   ```
   For each service, it checks:
   - the running tag is a full SHA, is a real commit in your repo, exists in ECR, and is the one Helm recorded
   - ECR rejects an overwrite of that tag, once a repo has two images

## Try it yourself

- **PR checks:** create a branch, change `apps/orders-api/app/main.py`, and open a PR. Only `orders-api` runs, stages 1–2.
- **Lint failure:** add an unused import to `main.py` and push to a branch. Stage 1 fails with a `ruff` annotation on the exact line.
- **Broken test:** break a JUnit test. `inventory-api` stops at stage 1, and nothing new goes to ECR.
- **Independent releases:** change only Java code on `main`. `inventory-api` deploys a new SHA, and `orders-api` keeps running its old one.
- **Rollback:** **Actions → orders-api → Run workflow** with `rollback_to_sha` = an earlier full SHA of an orders build (`git log --format=%H -- apps/orders-api`).
  Stages 1–2 are skipped, and 3–4 redeploy that SHA's image.

## Cost

GitHub Actions minutes are free for public repos. Private repos get a monthly allowance; a full run is roughly 6–10 runner-minutes per service.
