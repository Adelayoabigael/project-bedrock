# Project Bedrock — InnovateMart on Amazon EKS

This repository holds the infrastructure code, Kubernetes manifests, monitoring setup, and CI/CD pipelines for running InnovateMart's Online Boutique (`v0.10.7`) on Amazon EKS in `us-east-1`.

## Architecture

![Project Bedrock Architecture](architecture.png)

Everything lives inside a dedicated VPC (`project-bedrock-vpc`, `10.0.0.0/16`) split across `us-east-1a` and `us-east-1b`:

- **Networking:** Two public subnets host the internet-facing Application Load Balancer and a single NAT gateway for outbound traffic. Two private subnets hold the EKS worker nodes and ElastiCache Redis so neither layer is directly exposed to the internet.
- **Compute & Ingress:** An EKS `1.37` cluster (`project-bedrock-cluster`) runs three `t3.medium` Amazon Linux 2023 nodes (`bedrock-nodes`). The AWS Load Balancer Controller runs in `kube-system` using EKS Pod Identity (`bedrock-lbc`) rather than static node permissions, and provisions the ALB from `k8s/ingress.yaml`.
- **Application & Data:** All 11 Online Boutique microservices run in the `online-boutique` namespace using images built for `linux/amd64` and stored in Amazon ECR (`project-bedrock/*`). Instead of running an in-cluster Redis pod, `cartservice` connects to `bedrock-cart-redis` (ElastiCache `cache.t4g.micro`), reading its connection string from AWS Secrets Manager (`project-bedrock/cart-redis`).
- **Access & Observability:** Developers get read-only console/CLI access through `bedrock-dev-view` mapped to `AmazonEKSViewPolicy` via an EKS access entry. Cluster metrics and dashboards run in `monitoring` via `kube-prometheus-stack`, and control plane logs (`api`, `audit`, `authenticator`) stream to CloudWatch.

## Prerequisites

Before working with this stack locally, make sure you have:

- **Tools installed:** Git, Docker Desktop (with `buildx` for `linux/amd64` cross-builds), Terraform `1.11+`, AWS CLI v2, `kubectl`, Helm 3, and `jq`.
- **AWS bootstrap:** An AWS account in `us-east-1` with an S3 bucket (`bedrock-tfstate-bar1002`) created with versioning and Block Public Access enabled to store Terraform state.
- **GitHub settings:** A `production` environment configured in the repository with a required reviewer so Terraform changes on `main` wait for manual approval before applying.

## Rehearsal on the AWS Emulator

Before creating anything in AWS, I tested the entire Terraform configuration locally against the AWS Emulator (`127.0.0.1:9297`) so I could catch syntax, dependency, and ordering issues without spending money:

1. Built and ran the local AWS Emulator container on port `9297` and pointed `AWS_ENDPOINT_URL`, credentials, and the local CA bundle at `~/.aws/emulator/9297/`.
2. Added a local backend override (`terraform/emulator_override.tf`, kept out of Git via `.gitignore`) and ran Terraform with `-var-file=emulator.tfvars` (`use_emulator = true`), which switches provider endpoints to localhost and skips AWS Budgets.
3. Ran `terraform apply` and recorded the output in `evidence/emulator-apply.txt`, then ran a follow-up `terraform plan` into `evidence/emulator-replan.txt` to confirm zero configuration drift before moving to real AWS.

## Deploy

1. **Provision the AWS infrastructure:**
   ```bash
   cd terraform
   terraform init
   terraform apply
   ```
2. **Connect `kubectl` and install the AWS Load Balancer Controller:**
   ```bash
   aws eks update-kubeconfig --name project-bedrock-cluster --region us-east-1
   VPC_ID=\$(terraform output -raw vpc_id)
   helm repo add eks https://aws.github.io/eks-charts && helm repo update eks
   helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
     -n kube-system \
     --set clusterName=project-bedrock-cluster \
     --set region=us-east-1 \
     --set vpcId="\$VPC_ID" \
     --set serviceAccount.create=true \
     --set serviceAccount.name=aws-load-balancer-controller \
     --wait
   ```
3. **Build images and deploy Online Boutique:**
   Pushing to `main` triggers `.github/workflows/deploy.yml`, which builds all 11 images for `linux/amd64`, pushes them to ECR tagged with the commit SHA, pulls the Redis connection string from Secrets Manager, installs the `onlineboutique` Helm chart with `helm/values-eks.yaml`, and applies `k8s/ingress.yaml`.
4. **Install Prometheus and Grafana:**
   ```bash
   helm upgrade --install kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack \
     -n monitoring --create-namespace \
     -f monitoring/kps-values.yaml \
     --wait --timeout 10m
   ```

## Pipeline

Both workflows in `.github/workflows/` authenticate to AWS using GitHub OIDC (`bedrock-github-actions`), so no long-lived AWS access keys are stored in repository secrets:

- **`terraform.yml`:** Watches `terraform/**`. Opening a pull request runs `terraform fmt -check`, `terraform validate`, and posts the plan directly on the PR under `### Terraform plan`. Merging to `main` triggers `terraform apply -auto-approve` inside the protected `production` environment after manual sign-off.
- **`deploy.yml`:** Watches `src/**`, `helm/**`, and `k8s/**` (and supports manual `workflow_dispatch`). A matrix job builds and pushes all 11 microservice images in parallel under the same Git commit SHA, then a downstream `deploy` job upgrades the Helm release, applies the Ingress, and polls `http://$ALB/_healthz` until it gets HTTP `200`.

## Teardown

When tearing the environment down, follow this exact sequence so the Load Balancer Controller cleans up the ALB and its security groups before Terraform removes the VPC:

1. Delete the Ingress and wait until the ALB disappears from the EC2 console:
   ```bash
   kubectl delete -f k8s/ingress.yaml
   ```
2. Uninstall the Helm releases:
   ```bash
   helm uninstall kps -n monitoring
   helm uninstall onlineboutique -n online-boutique
   helm uninstall aws-load-balancer-controller -n kube-system
   ```
3. Destroy the Terraform-managed AWS resources:
   ```bash
   cd terraform && terraform destroy
   ```
4. Once final grading is complete, delete the `bedrock-dev-view` IAM access key if it still exists, then empty and delete the `bedrock-tfstate-bar1002` S3 state bucket.
