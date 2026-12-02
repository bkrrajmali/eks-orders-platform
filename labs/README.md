# Hands-on labs

Work through these in order. Each lab has a `README.md` covering what to build and why,
and a `verify.sh` that checks the "How you'll know it works" column and prints PASS/FAIL.

| Lab | Build | How you'll know it works | Verify | Where it runs |
|---|---|---|---|---|
| [1](lab1-actuator-micrometer/) | Instrument Spring Boot locally with Actuator and Micrometer | Generate traffic and find HTTP request counters and latency buckets | `verify.sh` | laptop |
| [2](lab2-helm-deployment/) | Package the API and define the EKS deployment with Helm | Readiness, resource requests, and a rolling update with 0 failed requests | `verify.sh` | laptop (kind) |
| [3](lab3-terraform/) | Provision the AWS environment with Terraform | ECR, EKS, and a **scoped** GitHub Actions deployment identity (OIDC, no keys) | `verify.sh` | AWS 💲 |
| [4](lab4-github-actions-pipeline/) | Build the CI/CD pipeline with GitHub Actions | Test, build, push, deploy and smoke-test an **immutable image tagged with the Git SHA** | `verify.sh [sha]` | AWS 💲 |
| [5](lab5-prometheus-grafana/) | Set up Prometheus and Grafana | Both app scrape targets UP; traffic, errors and latency graphed through Grafana | `verify.sh` | AWS 💲 |
| [6](lab6-logs-and-traces/) | Configure structured logging and distributed tracing | Find an Orders → Inventory trace and use its trace ID to locate the matching CloudWatch logs | `verify.sh [trace-id]` | AWS 💲 |
| [7](lab7-slos-and-alerts/) | Define SLIs, SLOs and alerts | 99.9% successful orders and 95% < 500 ms over 30 days; short-window alerts fire and resolve | `verify.sh [--drill availability\|latency]` | AWS 💲 |
| [8](lab8-incident-drills/) | Run incident drills and roll back | Slow dependency, 5xx regression, OOMKilled pod; each with alert, evidence, mitigation, recovery recorded | `drill.sh <drill> start\|evidence\|mitigate\|recover` | AWS 💲 |
| [9](lab9-teardown/) | Tear down the AWS lab | No project-owned resources left, including load balancers, NAT gateways and telemetry | `verify.sh` | AWS |

## Tools you need on your laptop

| Labs | Tools |
|---|---|
| 1 | Docker *or* JDK 21 + Maven; `curl`, `python3` |
| 2 | Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm 3 |
| 3–9 | AWS CLI v2, Terraform ≥ 1.6, kubectl, Helm 3, `git`, `curl`, `python3`, a GitHub account |

The verify scripts use only the Python standard library.

## Suggested schedule

- **Session A (free):** labs 1–2
- **Session B (~3 h):** labs 3–5
- **Session C (~3 h):** labs 6–8
- Run lab 9 at the end of **every** AWS session. Rebuilding is `terraform apply` + `scripts/bootstrap-cluster.sh` + one GitHub Actions run (~30 min).

## Running traffic (labs 5–8)

Most checks need live traffic. Start it once and leave it running:
```bash
ALB=http://$(kubectl -n shop get ingress orders-api -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
python3 traffic/generate_traffic.py --url "$ALB" --rps 10 --duration 0
```
