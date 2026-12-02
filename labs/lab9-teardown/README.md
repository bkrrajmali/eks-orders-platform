# Lab 9: Tear down the AWS lab

**Build:** a clean, ordered teardown.
**You'll know it works when:** an audit of the account finds **no project-owned resources** left. That includes the things Terraform
didn't create itself: the ALB, its target groups and security groups, and the telemetry log groups.

## Why order matters

Some resources are created *at runtime by controllers inside the cluster*, so Terraform doesn't know about them:

| Created by | Resource | Removed by |
|---|---|---|
| AWS Load Balancer Controller (from the `orders-api` Ingress) | ALB `orders-alb`, target groups `k8s-shop-…`, security groups | deleting the Ingress (`helm uninstall orders-api`) **while the controller is still running** |
| CloudWatch Observability add-on (Fluent Bit / agent) | log groups `/aws/containerinsights/demoeks/{application,dataplane,host,performance}` | `aws logs delete-log-group`, **after** the cluster is gone (otherwise they're recreated) |
| OpenTelemetry Collector | X-Ray traces | can't be deleted; expire after 30 days, no storage charge |

If you run `terraform destroy` first, the controller dies before it can delete the ALB. The ALB's network interfaces then keep the subnets
and VPC alive, `destroy` hangs, and the ALB keeps billing. So the order is:

1. `scripts/teardown.sh`: `helm uninstall` the apps, wait until `orders-alb` is gone, uninstall the add-ons (collector, Prometheus stack, ALB controller)
2. destroy the platform. Either:
   - **GitHub → terraform-aws-eks-platform → Actions → Terraform EKS → Run workflow**, branch `prod`, action `destroy`, confirm `demoeks`
     (that workflow also deletes any remaining ingresses and LoadBalancer services first)
   - or `./scripts/teardown.sh --destroy-platform`, which runs `terraform destroy` in `../terraform-aws-eks-platform` from your desktop

   This removes the cluster, nodes, NAT gateway, EIP, VPC, all ECR repos (`force_delete`), and the IAM roles: cluster, nodes, IRSA and app deploy.
   The shared GitHub OIDC provider and the S3 state bucket stay, because the platform pipeline needs them.
3. delete the Container Insights log groups (the script prints the command)

## Steps

```bash
./scripts/teardown.sh                                   # cluster cleanup, prints step 2 and 3
# step 2 in GitHub (or: ./scripts/teardown.sh --destroy-platform)
for g in application dataplane host performance; do aws logs delete-log-group --region us-east-1 --log-group-name /aws/containerinsights/demoeks/$g; done
./labs/lab9-teardown/verify.sh                          # defaults: TAG_KEY=project TAG_VALUE=demoeks CLUSTER=demoeks AWS_REGION=us-east-1
```

The audit checks:
- the platform's Terraform state is empty, and the EKS cluster, EC2 instances and EBS volumes are gone
- no load balancer tagged `elbv2.k8s.aws/cluster=demoeks`, and no `k8s-shop-*` target groups or controller security groups
- no NAT gateways, Elastic IPs or VPC tagged `project=demoeks`
- no ECR repos (`orders-api`, `inventory-api`) and no Container Insights log groups
- no IAM roles or policies named `demoeks-*`, and no cluster OIDC provider
- catch-all: the Resource Groups Tagging API finds nothing else tagged `project=demoeks`

If anything is left, delete it by hand (the output names it) and re-run the audit.
Finally, check **Billing → Bills** the next day. EKS, EC2, NAT and ELB charges should stop on the teardown date.
