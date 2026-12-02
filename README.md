# DevOps Care Guide

A small FastAPI service packaged for local use, deployed to EC2 with Terraform
and GitHub Actions, and accompanied by a local Kubernetes deployment and
metrics/logging stack.

## Architecture

```mermaid
flowchart LR
  Commit[Code commit] --> CI[GitHub Actions: lint, tests, coverage, image scan]
  CI -->|main or version tag| ECR[Amazon ECR: SHA and semantic tags]
  ECR --> SSM[AWS Systems Manager]
  SSM --> EC2[EC2 Docker host]
  Commit --> Kind[Local kind cluster: 2+ replicas, Service, HPA]
  App[App and host/container metrics] --> Prom[Prometheus]
  AppLogs[Container JSON logs] --> Alloy[Grafana Alloy]
  Alloy --> Loki[Loki]
  Prom --> Grafana[Grafana dashboards and alerts]
  Loki --> Grafana
  Node[Node Exporter] --> Prom
  CAdvisor[cAdvisor] --> Prom
```

## Prerequisites

- Python 3.12 and pip for local tests and running the service.
- Docker Engine with Docker Compose v2 for the app and monitoring stack.
- kind, kubectl, and a Kubernetes Metrics Server for the Kubernetes and HPA
  steps.
- Terraform 1.10+, AWS CLI credentials, an AWS account, and a pre-created S3
  state bucket for Terraform.
- Bash on Linux for `scripts/system_health.sh` and its systemd timer. On
  Windows, use WSL or a Linux host for these steps.

## Run locally

Install dependencies and run the app tests:

```bash
python -m pip install -r requirements-dev.txt
python -m pytest --cov=main --cov-report=term-missing --cov-fail-under=80
python -m ruff check .
```

The Compose file requires a Grafana password to be supplied from the shell,
even when only the app service is started. In PowerShell, set it for the
current terminal:

```powershell
$env:GRAFANA_ADMIN_PASSWORD = Read-Host "Grafana admin password"
docker compose up --build -d app
```

In Bash:

```bash
export GRAFANA_ADMIN_PASSWORD='choose-a-local-password'
docker compose up --build -d app
```

The service is available at `http://localhost:8080/`; health and metrics are
at `/health` and `/metrics`. Stop it with `docker compose down`.

### Observability stack

Start all six monitoring components with the app:

```bash
docker compose --profile monitoring up --build -d
```

Grafana is available at `http://localhost:3000` (user defaults to `admin`;
password is `GRAFANA_ADMIN_PASSWORD`). The three provisioned dashboards are
named **Application**, **Host**, and **Containers**. Prometheus, Loki, Alloy,
Node Exporter, and cAdvisor are not published to the host. Their data is stored
in named Docker volumes; `docker compose down -v` deletes that data.

Prometheus retains 15 days of metrics. Loki retains 7 days of logs. Alloy
discovers Docker containers through the mounted Docker socket and parses the
application JSON `level` and route-template `path` fields. Only `level` and
`path` are promoted to log labels; request paths are route templates (or
`unmatched`), not arbitrary URLs, to limit label cardinality.

Node Exporter mounts the host root filesystem read-only and uses host PID
information. Alloy uses the Docker API socket to discover and read container
logs. Although its socket file mount is marked read-only, that does not make
Docker API operations read-only; treat access as privileged. cAdvisor is
privileged and mounts host `/`, `/var/run`, `/sys`, `/var/lib/docker`,
`/dev/disk`, and `/dev/kmsg` to inspect container/cgroup metrics. Run this
stack only on a trusted development machine. Docker Desktop reports its Linux
VM's host metrics rather than the physical Windows host metrics.

The Prometheus rules alert when the app is unreachable for 2 minutes, the
5-minute error ratio exceeds 5% for 5 minutes, a non-ephemeral filesystem
exceeds 80% for 10 minutes, or a container stays above 90% of its memory limit
for 5 minutes. The durations avoid paging on a single failed scrape or short
load spike while still surfacing sustained resource pressure.

On the Application dashboard, correlate the error-rate panel's time range with
the adjacent application logs panel. Filter by `level="ERROR"` or the route
`path` (client errors are logged at `WARNING`; server errors at `ERROR`),
inspect the timestamp and structured status/message, then compare the spike
with request rate and p95/p99 latency to distinguish a failing route from a
general saturation event. The log panel selects the Compose `app` service so
errors from the monitoring components do not obscure the application events.

### Dashboard screenshots

These sample captures were taken from the locally provisioned Grafana
dashboards:

**Application**

![Application request rate](./docs/screenshots/application.png)
![Application error rate](./docs/screenshots/application-latency.png)
![Application logs](./docs/screenshots/application-logs.png)

**Host**

![Host CPU usage](./docs/screenshots/host.png)
![Host memory usage](./docs/screenshots/host-details.png)
![Host filesystem and network usage](./docs/screenshots/host-network.png)

**Containers**

![Container CPU and memory](./docs/screenshots/containers.png)
![Container memory relative to limit](./docs/screenshots/containers-details.png)

## Kubernetes (kind)

Build and load the local image, then apply the Kustomize resources:

```bash
docker build --build-arg APP_VERSION=1.0.0 -t devops-care-guide:1.0.0 .
kind load docker-image devops-care-guide:1.0.0
kubectl apply -k k8s
kubectl rollout status deployment/devops-care-guide -n devops-care-guide
kubectl port-forward -n devops-care-guide service/devops-care-guide 8080:80
```

The service is then available at `http://localhost:8080`. The deployment has
two replicas, zero-unavailable rolling updates, resource requests/limits,
startup/liveness/readiness probes, a non-root identity, a read-only root
filesystem, and a read-only security profile. The HPA scales from two to five
replicas at 70% average CPU utilization. A Metrics Server must be installed
and reporting metrics (`kubectl top nodes`) for HPA decisions to work.

No real secret is committed. The deployment accepts an optional
`devops-care-guide-secrets` Secret containing `APP_SECRET`; the current app
does not consume it. For a future integration, create the value outside source
control, for example in PowerShell:

```powershell
$env:APP_SECRET = Read-Host "Secret value"
kubectl create secret generic devops-care-guide-secrets `
  --namespace devops-care-guide `
  --from-literal=APP_SECRET="$env:APP_SECRET"
```

Do not apply `k8s/secret.example.yaml` as-is or commit a filled-in copy. In
production, use an external secret manager (for example AWS Secrets Manager
with the Secrets Store CSI Driver) rather than storing credentials in Git.

To demonstrate a zero-unavailable update, build/load a new image and update
the deployment:

```bash
docker build --build-arg APP_VERSION=1.0.1 -t devops-care-guide:1.0.1 .
kind load docker-image devops-care-guide:1.0.1
kubectl set image deployment/devops-care-guide \
  app=devops-care-guide:1.0.1 -n devops-care-guide
kubectl rollout status deployment/devops-care-guide -n devops-care-guide
```

Rollback the update:

```bash
kubectl rollout undo deployment/devops-care-guide -n devops-care-guide
kubectl rollout status deployment/devops-care-guide -n devops-care-guide
```

The update and rollback were exercised on kind v1.37.0. Both rollout
operations completed successfully; after rollback, both replicas were
available on `devops-care-guide:1.0.0`:

```text
deployment.apps/devops-care-guide image updated
deployment "devops-care-guide" successfully rolled out
deployment.apps/devops-care-guide rolled back
deployment "devops-care-guide" successfully rolled out

IMAGE                    AVAILABLE
devops-care-guide:1.0.0  2
```

The deployed pod's `/health` endpoint returned `{"status":"healthy"}`.

For production on EKS, use an ingress controller and managed TLS, workload
identity (EKS Pod Identity or IRSA), external secrets, managed node groups or
Karpenter, network policies, and a managed or separately operated observability
stack. Keep deployment manifests environment-specific through Kustomize
overlays or Helm values.

## Health automation

Run one report on Linux:

```bash
bash scripts/system_health.sh --disk 80 --cpu 90 --mem 85
bash scripts/system_health.sh --json
```

The script appends to `health_log.txt`, rotates the prior log to
`health_log.txt.1` at its configured size, and returns 0 (healthy), 1
(warning), 2 (critical), or 3 (invalid input/runtime error). Install the
five-minute systemd timer on a Linux server:

```bash
sudo install -m 0750 scripts/system_health.sh /usr/local/sbin/system_health.sh
sudo install -m 0644 scripts/system-health.service /etc/systemd/system/
sudo install -m 0644 scripts/system-health.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

Reports are stored under `/var/lib/system-health/health_log.txt`; service
output is also available with `journalctl -u system-health.service`.

## Terraform

Terraform provisions an EC2 app host, security group, least-privilege instance
role, and CloudWatch log group. Remote state uses an S3 backend with native
locking. The backend bucket must be created and secured before initialization.
Detailed bootstrap and environment instructions are in
[terraform/README.md](./terraform/README.md).

Example staging plan:

```bash
cp terraform/environments/staging/backend.hcl.example \
  terraform/environments/staging/backend.hcl
cp terraform/environments/staging/terraform.tfvars.example \
  terraform/environments/staging/terraform.tfvars
# Edit backend.hcl to use your pre-created state bucket.
terraform -chdir=terraform init \
  -backend-config=environments/staging/backend.hcl
terraform -chdir=terraform validate
terraform -chdir=terraform plan \
  -var-file=environments/staging/terraform.tfvars
```

Review the plan before applying. Restrict `allowed_application_cidrs` to the
intended clients before creating resources. After testing, run
`terraform -chdir=terraform destroy -var-file=environments/staging/terraform.tfvars`
with the same backend configuration. No AWS apply or successful deployment
evidence is claimed by this repository guide.

## CI/CD pipeline

The GitHub Actions workflow runs Ruff, tests with an 80% coverage floor,
Hadolint, ShellCheck, and a CRITICAL-only Trivy image gate on pull requests.
Pushes to `assessment-submission` run these checks without publishing or
deploying. Pushes to `main` and stable `vMAJOR.MINOR.PATCH` tags build a
multi-architecture image, scan it, publish it to ECR, and deploy to EC2 through
SSM. The workflow uses GitHub OIDC rather than long-lived AWS access keys. It
tags images by commit SHA and semantic version; `main` builds also receive a
unique `MAJOR.MINOR.PATCH-main.RUN_NUMBER` prerelease tag.

Configure these variables in the GitHub `production` Environment:
`AWS_REGION`, `ECR_REPOSITORY`, `AWS_ECR_PUBLISH_ROLE_ARN`,
`AWS_SSM_DEPLOY_ROLE_ARN`, and `EC2_INSTANCE_ID`. `APP_HOST_PORT` is optional
and defaults to `8080`. Configure both AWS role trust policies for this
repository and the `production` environment, and provision an SSM-managed EC2
instance with ECR pull access. The workflow implementation and exact IAM
permissions are documented in
[.github/workflows/ci.yml](./.github/workflows/ci.yml) and the Terraform
guide.

## Deployment & Rollback Strategy

Pull requests must pass lint, tests, coverage, Dockerfile and shell checks, and
the critical-vulnerability image scan. A push to `main` or a stable semantic
version tag builds and scans the multi-architecture image before it is
published and deployed. The commit SHA is the deployment identifier. GitHub
Actions sends the deployment command through SSM, probes `/health`, and
restores the previous image if the smoke test fails.

The EC2 workflow replaces a single container, so it can briefly interrupt
service. A load-balanced blue/green or rolling deployment would avoid this.
For Kubernetes, use the rolling update strategy in the Deployment and revert
with `kubectl rollout undo`, as demonstrated in the Kubernetes section above.

## Container image

The Dockerfile uses a Python Alpine release pinned by version and digest, a
multi-stage build, non-root runtime user, OCI labels, and a health check. Build
and inspect its local image size with:

```bash
docker build --build-arg APP_VERSION=1.0.0 -t devops-care-guide:1.0.0 .
docker image inspect devops-care-guide:1.0.0 --format '{{.Size}}'
```

The local `docker image inspect` size for the validated linux/amd64 image is
97,567,372 bytes (about 93.05 MiB, uncompressed). Image size depends on the
platform; report this local image size separately from compressed registry
transfer size.

## Design Decisions

- Alpine reduces the runtime footprint; the trade-off is musl compatibility,
  so dependencies must provide compatible wheels or be built in the builder
  stage.
- EC2 is used as the assessment's simple deployment target instead of ECS/EKS.
  The local Kubernetes setup demonstrates probes, rollout controls, and HPA
  separately.
- CI uses short-lived OIDC credentials. The EC2 instance role is scoped to ECR
  image pulls, SSM, and its CloudWatch log group; no static AWS keys are used.
- Container tags include immutable commit SHAs; stable releases use validated
  semantic-version tags. The deployment script rolls back to the prior image
  when its health check fails.

## Security Considerations

- No AWS credentials or application secrets are committed. GitHub uses
  short-lived OIDC credentials; Kubernetes secrets must be created outside
  source control.
- The EC2 instance role is scoped to ECR image pulls, SSM, and its CloudWatch
  log group. Terraform example CIDRs are placeholders, not production
  allowlists; restrict ingress to intended clients before applying.
- Compose publishes the app for local testing and Grafana on loopback. The
  monitoring services remain on an internal network. Documented Docker socket,
  host mounts, and cAdvisor privileges are needed for collection and should
  only be used on a trusted development machine.
- Pull-request image scans fail on CRITICAL vulnerabilities. Review scan
  results and update affected dependencies or base images before release.

## Approximate AWS monthly cost

Illustrative us-east-1 estimate for one continuously running `t3.small`, a
20-GiB gp3 root volume, one public IPv4 address, modest CloudWatch ingestion,
and a small ECR repository: **roughly USD $22–$30/month**, excluding taxes,
significant data transfer, and support. The local kind and Docker observability
stacks add no managed-cluster charges. Confirm current regional rates with the
AWS Pricing Calculator before deployment; usage and log retention can change
the total.

## Assessment evidence and remaining manual steps

The application tests, Ruff, ShellCheck, Terraform formatting and validation,
Kustomize rendering, Docker build and health check, and a kind Kubernetes
rollout/rollback have been run locally. Sample dashboard screenshots are
included above. The Docker image measured 97,567,372 bytes locally. A Terraform
plan against AWS and a GitHub Actions/AWS deployment run remain outstanding;
do not apply or publish infrastructure without the required credentials and
authorization.

## What I would improve with more time

- Replace the single EC2 container deployment with a load-balanced
  blue/green release so health-check failures can roll back without a brief
  interruption.
- Exercise the AWS workflow with narrowly scoped OIDC roles, record a reviewed
  Terraform plan and successful deployment, and destroy temporary resources
  afterward.
- Validate the Kubernetes HPA with Metrics Server and a repeatable load test;
  add production overlays, network policies, and external secret integration.
- Add service-level objectives and distributed tracing so alerts and
  dashboards cover end-to-end request behavior.

## AI tool use

AI assistance was used to help implement and document the assessment. Review
and understand each configuration and command before presenting or deploying
it.
