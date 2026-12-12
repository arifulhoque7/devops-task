# devops-task

A small Go web service taken from source code to a production-ready, observable and securely deployed state: container image, CI/CD with security gates, AWS infrastructure as code, Kubernetes, a full metrics and logging stack, and a host health script.

| Area | What is here | Where |
|---|---|---|
| App | Go service: `/`, `/health`, `/metrics`, JSON logs, graceful SIGTERM, unit tests (83% coverage) | [`app/`](app/) |
| Container | Multi-stage, distroless, non-root, digest-pinned, 15 MB | [`Dockerfile`](Dockerfile), [`docker-compose.yml`](docker-compose.yml) |
| CI/CD | PR gate (lint, test, coverage, hadolint, shellcheck, Trivy) and main pipeline (multi-arch, GHCR, signing, SBOM, deploy over SSM with rollback) | [`.github/workflows/`](.github/workflows/) |
| IaC | EC2 + least-privilege IAM + CloudWatch Logs + S3 remote state with locking, staging and production | [`terraform/`](terraform/) |
| Kubernetes | Kustomize manifests, HPA, PDB, restricted Pod Security, zero-downtime rollout demo | [`k8s/`](k8s/) |
| Observability | Prometheus, Alertmanager, Loki, Alloy, Node Exporter, cAdvisor, Grafana, all provisioned as code | [`monitoring/`](monitoring/) |
| Automation | `system_health.sh` with thresholds, exit codes, JSON, rotation, webhook, systemd timer | [`scripts/`](scripts/) |

## Contents

1. [Quick start](#1-quick-start)
2. [Requirements checklist](#2-requirements-checklist)
3. [Architecture](#3-architecture)
4. [The application](#4-the-application)
5. [Container image](#5-container-image)
6. [CI/CD pipeline](#6-cicd-pipeline)
7. [Infrastructure as code (Terraform)](#7-infrastructure-as-code-terraform)
8. [Kubernetes](#8-kubernetes)
9. [Observability](#9-observability)
10. [Linux health script](#10-linux-health-script)
11. [Design decisions](#11-design-decisions)
12. [Deployment and rollback strategy](#12-deployment-and-rollback-strategy)
13. [Security considerations](#13-security-considerations)
14. [AWS cost estimate](#14-aws-cost-estimate)
15. [What I would improve with more time](#15-what-i-would-improve-with-more-time)
16. [Use of AI tools](#16-use-of-ai-tools)

---

## 1. Quick start

### Prerequisites

| Tool | Version used | Needed for |
|---|---|---|
| Docker with Compose v2 | Docker 29.9, Compose 5.7 | app and monitoring stack |
| Go | 1.27 | running unit tests outside Docker (optional) |
| k3d + kubectl | k3d 5.9, kubectl 1.36 | Kubernetes section |
| Terraform | 1.17 (any >= 1.10) | AWS section |
| AWS CLI v2 + an AWS account | | AWS section |
| shellcheck, hadolint | 0.12, 2.16 | running the linters locally (optional) |

Everything was built and tested on macOS (Apple silicon) with Docker Desktop, and the CI runs on Ubuntu.

### Run the app

```bash
cp .env.example .env            # local settings; .env is git-ignored
docker compose up -d --build    # app only
curl -s localhost:8080/         # {"message":"Hello from DevOps Task!","status":"running","version":"local"}
curl -s localhost:8080/health   # {"status":"ok"}
curl -s localhost:8080/metrics | grep http_requests_total
```

### Run the app with the observability stack

```bash
cp .env.example .env            # set GRAFANA_ADMIN_PASSWORD (and DISCORD_WEBHOOK_URL if you want alerts in Discord)
docker compose --profile monitoring up -d --build
docker compose --profile monitoring ps   # all 8 services should be Up (app and grafana "healthy")
```

Open Grafana at **http://localhost:3000** and log in with `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` from your `.env`. The **Application** dashboard is the home page; the **Host** and **Containers** dashboards are in the "DevOps Task" folder (or use the links at the top right of each dashboard).

Generate some traffic, including errors (the `/error` endpoint exists only when `CHAOS_ENABLED=true`, which `.env.example` sets for local use):

```bash
for i in $(seq 1 300); do curl -s -o /dev/null localhost:8080/; curl -s -o /dev/null localhost:8080/error; sleep 0.2; done
```

Stop everything with `docker compose --profile monitoring down` (add `-v` to delete the stored metrics and logs).

### Run the tests and linters

```bash
cd app && go test -race -cover ./... && cd ..      # unit tests
golangci-lint run ./app/...                        # Go lint (v2)
hadolint Dockerfile
shellcheck scripts/*.sh k8s/*.sh .github/scripts/*.sh
terraform fmt -check -recursive terraform
terraform -chdir=terraform init -backend=false && terraform -chdir=terraform test
```

Without Go installed: `docker run --rm -v "$PWD/app:/src" -w /src golang:1.27.5-alpine go test -cover ./...`

---

## 2. Requirements checklist

Each requirement of the brief, where it is implemented and how it was verified.

> **AWS parts not applied.** I could not create an AWS account during the assessment window: sign-up needs a payment card enabled for international transactions, which I did not have. The Terraform code and the EC2 deploy path are therefore complete, validated and tested offline, but no real `terraform apply` or EC2 deploy run exists. What was verified instead: `terraform validate` and a Trivy IaC scan of both stacks, `terraform test` planning **both environments** against a mocked AWS provider with security assertions ([`terraform/tests/`](terraform/tests/environments.tftest.hcl), output in [`docs/evidence/terraform-test.txt`](docs/evidence/terraform-test.txt)), the rendered user data, the deploy and rollback script against a real Docker engine, and the real CD pipeline building, scanning, signing and publishing the image. With an account, [section 7](#7-infrastructure-as-code-terraform) produces the plan and apply evidence with no code changes.

| Requirement | Implementation | Verified by |
|---|---|---|
| **Step 1: App and container** | | |
| `GET /` JSON with message, status, version | [`app/server.go`](app/server.go) | unit test `TestRoot`, curl |
| `GET /health` liveness/readiness | returns 503 while draining after SIGTERM | `TestHealthTurnsUnavailableWhileDraining` |
| `GET /metrics` with request count, error count, latency histogram | `http_requests_total`, `http_request_errors_total`, `http_request_duration_seconds` | `TestMetricsExposeRequestCountErrorsAndLatency` |
| Config from env (port, log level, environment) | `PORT`, `LOG_LEVEL`, `APP_ENV` in [`app/config.go`](app/config.go) | `TestLoadConfigFromEnv` |
| JSON logs to stdout | `log/slog` JSON handler | container logs, Loki |
| Graceful shutdown on SIGTERM | [`app/main.go`](app/main.go) | `TestGracefulShutdownOnSIGTERM` sends a real SIGTERM |
| Unit tests | [`app/server_test.go`](app/server_test.go), 6 tests, 83% coverage | CI job "Go lint, test, coverage" |
| Multi-stage build, minimal final image, size in README | distroless static, **15.0 MB** ([section 5](#5-container-image)) | `docker history` |
| Base image pinned | both stages pinned by tag and `sha256` digest | hadolint |
| Non-root | UID/GID 65532 | CI smoke test checks `.Config.User` |
| HEALTHCHECK, OCI labels, `.dockerignore` | binary self-probe, 6 OCI labels, allow-list `.dockerignore` | `docker inspect` |
| Compose on port 8080 with health check, restart policy, limits | [`docker-compose.yml`](docker-compose.yml) | `docker compose ps` shows `healthy` |
| **Step 2: CI/CD** | | |
| PR: lint, tests, coverage | [`ci.yml`](.github/workflows/ci.yml) job `app`, coverage in job summary, 70% gate | |
| PR: hadolint and shellcheck | job `lint` | |
| PR: build and Trivy, fail on CRITICAL | job `image`, `--exit-code 1 --severity CRITICAL` | |
| main: multi-arch amd64 + arm64 with layer cache | [`cd.yml`](.github/workflows/cd.yml), GitHub Actions cache (`type=gha`) | |
| Tags: commit SHA and semantic version, not `latest` | `1.0.<run>` and `sha-<commit>`, `latest=false` | |
| Push to a registry | GHCR with the built-in `GITHUB_TOKEN` | |
| Deploy to EC2 via SSM, smoke test `/health`, auto rollback | [`deploy.yml`](.github/workflows/deploy.yml) + [`scripts/deploy.sh`](scripts/deploy.sh) | local run: [`docs/evidence/deploy-rollback-local.txt`](docs/evidence/deploy-rollback-local.txt); not run on AWS (no account) |
| No hardcoded secrets, documented | OIDC to AWS, no stored secrets at all ([section 6.4](#64-secrets-and-variables)) | |
| **Step 3: Terraform** | | |
| EC2 in a VPC, SG with only required ports | default VPC, inbound 80 only, no SSH | `terraform validate`, Trivy IaC scan, `terraform test` (fails if port 22 is opened) |
| IAM instance profile, least privilege, no static keys | SSM core + write to one log group | `terraform test` asserts the instance role's actions and the deploy role's trust per environment |
| User data installs Docker and runs the app | [`terraform/user_data.sh.tftpl`](terraform/user_data.sh.tftpl) | rendered and `bash -n` checked |
| Logs to CloudWatch with retention | Docker `awslogs` driver, `retention_in_days` per env | `terraform test`: 7 days staging, 30 days production |
| Remote state in S3 with locking | S3 backend, `use_lockfile = true` (native S3 locking) | |
| Same code for staging and production | `envs/*.tfvars` + `envs/*.s3.tfbackend` | `terraform test` plans both environments |
| Plan output and apply evidence | not produced: no AWS account (see the note above) | offline tests instead |
| **Step 4: Kubernetes** | | |
| Deployment, 2+ replicas, rolling update, probes on `/health` | [`k8s/deployment.yaml`](k8s/deployment.yaml) | |
| Requests and limits | 50m/32Mi requests, 250m/128Mi limits | |
| Service and Ingress | Traefik Ingress (k3d built-in), port-forward documented | |
| ConfigMap and Secret, no plain-text secret committed | `configMapGenerator`, `secretGenerator` from git-ignored `secret.env` | |
| securityContext: non-root, read-only root FS | plus drop ALL caps, seccomp, `restricted` Pod Security | namespace enforces `restricted` |
| HPA on CPU | [`k8s/hpa.yaml`](k8s/hpa.yaml), 2 to 6 pods at 70% | `kubectl get hpa` shows `cpu: 2%/70%` |
| Zero-downtime rollout and `rollout undo` with output | [`k8s/demo-rollout.sh`](k8s/demo-rollout.sh) | 0 failed of 411 requests ([section 8.3](#83-zero-downtime-rolling-update-and-rollback)) |
| EKS production notes | [section 8.5](#85-what-changes-on-eks-in-production) | |
| **Step 5: Observability** | | |
| All six components | Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor (+ Alertmanager) | `docker compose ps` |
| Scrape app, Node Exporter, cAdvisor; retention | 15 days / 2 GB | Prometheus targets all `up` |
| Alloy Docker discovery, JSON parsing, low cardinality, Loki retention | [`monitoring/alloy/config.alloy`](monitoring/alloy/config.alloy), 7 days | Loki labels: `service`, `project`, `level` |
| Data sources and dashboards provisioned from files | [`monitoring/grafana/`](monitoring/grafana/) | |
| Application, Host, Containers dashboards (memory vs limit) | 3 JSON dashboards | screenshots in [section 9.5](#95-dashboards) |
| Logs panel next to metrics | Application dashboard | |
| 4+ alert rules with reasoning | 6 rules ([section 9.6](#96-alerts)) | `promtool check config`, `AppHighErrorRate` seen firing |
| Grafana credentials from env | `${GRAFANA_ADMIN_PASSWORD:?}`, compose refuses to start without it | |
| Only Grafana exposed, internal network | `monitoring` network is `internal: true`, Grafana on `127.0.0.1:3000` | |
| Pinned images, documented privileges | [section 9.7](#97-hygiene-and-security) | |
| Screenshots and error-spike walkthrough | [sections 9.5 and 9.8](#95-dashboards) | |
| **Step 6: Health script** | | |
| CPU, memory, all disks, load, top 5 by memory | [`scripts/system_health.sh`](scripts/system_health.sh) | tested in a Debian 13 container |
| Timestamped log, `--json` | `health_log.txt` | |
| Threshold flags with defaults, `[WARNING]` | `--cpu 90 --mem 85 --disk 80` (+ `--*-crit`) | |
| Exit codes 0/1/2 | plus 3 for usage errors | |
| Log rotation | size based, keeps N files | |
| `set -euo pipefail`, shellcheck clean, `--help` | | CI shellcheck |
| Every 5 minutes | systemd service + timer, and a cron alternative | |
| **Bonus** | | |
| Alertmanager routing to Discord | [`monitoring/alertmanager/alertmanager.yml`](monitoring/alertmanager/alertmanager.yml) | |
| Health script webhook | `HEALTH_WEBHOOK_URL` (Slack or Discord) | |
| Image signing and SBOM | cosign keyless signing, BuildKit SBOM and provenance attestations | |

---

## 3. Architecture

### Delivery: commit to EC2

```mermaid
flowchart LR
    dev[Developer] -->|branch + PR| gh[GitHub]
    subgraph CI["CI: every pull request"]
        direction TB
        l1[golangci-lint<br/>go test -race + coverage] --> ok{all green?}
        l2[hadolint, shellcheck<br/>terraform validate<br/>kubeconform, promtool] --> ok
        l3[docker build<br/>smoke test<br/>Trivy: fail on CRITICAL] --> ok
    end
    gh --> CI
    ok -->|merge to main| CD
    subgraph CD["CD: push to main"]
        direction TB
        b[build amd64 + Trivy gate] --> p[buildx amd64 + arm64<br/>tags 1.0.N and sha-...]
        p --> s[cosign sign<br/>SBOM + provenance]
    end
    s --> reg[(GHCR)]
    CD -->|OIDC: short-lived role| aws[AWS STS]
    aws --> ssm[SSM Run Command]
    ssm --> stg[EC2 staging<br/>deploy.sh: pull, swap,<br/>smoke test, auto rollback]
    stg -->|external smoke test ok<br/>+ reviewer approval| prod[EC2 production]
    reg -. docker pull .-> stg
    reg -. docker pull .-> prod
    stg --> cw[(CloudWatch Logs)]
    prod --> cw
```

### Kubernetes (local k3d)

```mermaid
flowchart LR
    img[docker build<br/>devops-task:1.0.0 / 1.1.0] -->|k3d image import| nodes
    kz[kubectl apply -k k8s/] --> api[API server<br/>Pod Security: restricted]
    api --> dep[Deployment<br/>2+ replicas, maxUnavailable 0]
    hpa[HPA: CPU 70%] --> dep
    ms[metrics-server] --> hpa
    cm[ConfigMap + Secret<br/>generated, hashed names] --> dep
    dep --> nodes[pods on 2 agent nodes]
    user[curl devops-task.localhost:8081] --> lb[k3d load balancer] --> tr[Traefik Ingress] --> svc[Service] --> nodes
```

### Observability: how metrics and logs reach Grafana

```mermaid
flowchart LR
    subgraph host[Docker host]
        app[app :8080<br/>/metrics, JSON logs]
        ne[Node Exporter<br/>/proc, /sys, /]
        ca[cAdvisor<br/>cgroups, Docker API]
        dock[(Docker engine<br/>container stdout)]
    end
    subgraph internal["internal network (no host ports)"]
        prom[Prometheus<br/>15d retention, alert rules]
        am[Alertmanager]
        alloy[Grafana Alloy<br/>Docker discovery, JSON parse]
        loki[Loki<br/>7d retention]
    end
    app -->|scrape| prom
    ne -->|scrape| prom
    ca -->|scrape| prom
    prom -->|firing alerts| am -->|webhook| discord[Discord]
    dock -->|log tail via docker.sock| alloy -->|push| loki
    prom --> graf[Grafana<br/>127.0.0.1:3000 only]
    loki --> graf
    am --> graf
    user[Engineer] --> graf
```

---

## 4. The application

Go 1.27, standard library HTTP server, one dependency (`prometheus/client_golang`).

| Endpoint | Response |
|---|---|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"1.0.42"}` |
| `GET /health` | `200 {"status":"ok"}`, or `503 {"status":"shutting_down"}` while draining |
| `GET /metrics` | Prometheus text format |
| `GET /error` | `500`, only when `CHAOS_ENABLED=true` (used to demo alerts and the runbook) |

**Configuration** (all from environment variables):

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8080` | listen port |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `APP_ENV` | `development` | stamped on every log line |
| `SHUTDOWN_TIMEOUT` | `15s` | max time to drain in-flight requests |
| `API_KEY` | empty | example secret (from a Kubernetes Secret); only "configured: true/false" is logged |
| `CHAOS_ENABLED` | `false` | enables `/error` |

The version is compiled in with `-ldflags "-X main.version=..."` from the CI version, so the running binary always reports what was built.

**Metrics**: `http_requests_total{method,route,code}`, `http_request_errors_total{method,route}` (5xx), `http_request_duration_seconds{method,route}` histogram, `app_build_info{version}`, plus Go runtime and process metrics. The `route` label is the matched route pattern, not the raw URL: a scanner hitting thousands of random paths creates one `unmatched` series instead of thousands.

**Logs**: one JSON line per request with `method`, `path`, `status`, `duration_ms`, `remote_addr`, `user_agent`, and on every line `service`, `env`, `version`. 5xx are logged at `error`, 4xx at `warn`, and `/health` and `/metrics` at `debug` so probe and scrape traffic does not drown real requests.

**Graceful shutdown**: on SIGTERM the app marks itself not ready (`/health` returns 503), stops accepting connections and waits up to `SHUTDOWN_TIMEOUT` for in-flight requests. The test `TestGracefulShutdownOnSIGTERM` starts the real server and sends SIGTERM to the test process.

```text
{"time":"2026-12-12T05:09:21.16Z","level":"INFO","msg":"shutdown signal received, draining connections","service":"devops-task","env":"development","version":"1.0.0","timeout":"15s"}
{"time":"2026-12-12T05:09:21.16Z","level":"INFO","msg":"server stopped cleanly","service":"devops-task","env":"development","version":"1.0.0"}
```

---

## 5. Container image

**Final image size: 15.0 MB** uncompressed (sum of layers from `docker history`: 9.3 MB Go binary on 5.7 MB distroless static base), about **5 MB** compressed download. Measured on linux/arm64; the amd64 image is the same within a few hundred KB. (Docker Desktop's `docker image ls` shows 19.6 MB for the same image because its containerd image store also counts the compressed blobs.)

What the [`Dockerfile`](Dockerfile) does and why:

- **Two stages.** `golang:1.27.5-alpine` builds a static binary (`CGO_ENABLED=0`, `-trimpath -s -w`); the runtime stage is `gcr.io/distroless/static-debian13:nonroot`, which has no shell, no package manager and nothing to exploit beyond CA certificates and tzdata.
- **Pinned by digest.** Both base images are pinned by tag and `sha256` digest, so a rebuild cannot silently pick up a different image. Dependabot proposes digest bumps weekly.
- **Cross-compiled, not emulated.** The build stage runs on `$BUILDPLATFORM` and sets `GOOS/GOARCH` from `$TARGETOS/$TARGETARCH`, so the arm64 image builds at native speed without QEMU.
- **Layer caching.** `go.mod`/`go.sum` are copied and downloaded before the source, and BuildKit cache mounts keep the module and build caches between builds.
- **Non-root.** `USER 65532:65532`.
- **HEALTHCHECK without curl.** Distroless has no curl, so the binary has a `-healthcheck` flag that probes its own `/health` and exits 0 or 1.
- **OCI labels** for title, description, source, version, revision and creation time (the last three filled by CI build args).
- **`.dockerignore` as an allow-list**: everything is excluded except `app/*.go`, `go.mod`, `go.sum`; tests are excluded too. Nothing else (like `.env`) can leak into the build context.

[`docker-compose.yml`](docker-compose.yml) runs it on port 8080 with a health check, `restart: unless-stopped`, CPU and memory limits and reservations, `stop_grace_period: 20s` (longer than the app's drain timeout), a read-only root filesystem, all capabilities dropped and `no-new-privileges`, plus log rotation on the json-file driver.

---

## 6. CI/CD pipeline

All third-party actions are pinned to a full commit SHA (with the version in a comment) so a moved tag cannot change what runs. Trivy runs from its container image pinned by digest. Dependabot keeps actions, Go modules, base images, compose images and Terraform providers up to date.

### 6.1 Pull requests: [`ci.yml`](.github/workflows/ci.yml)

Three parallel jobs; all must pass (enforce with a branch protection rule on `main`).

| Job | Steps |
|---|---|
| Go lint, test, coverage | golangci-lint v2, `go test -race -covermode=atomic`, per-function coverage in the job summary, **fails below 70%**, coverage file uploaded as an artifact |
| Dockerfile, shell, IaC and config lint | hadolint; shellcheck on every script; `terraform fmt -check` and `validate` for both stacks; **Trivy IaC scan, fails on HIGH/CRITICAL**; kustomize build + kubeconform (strict); `docker compose config`, `promtool check config`, `amtool check-config`, `alloy fmt`, dashboard JSON validity |
| Build, smoke test and scan image | Buildx build with GitHub Actions cache, run the container and curl `/`, `/health`, `/metrics`, assert the image user is non-root, **Trivy image scan fails on CRITICAL**, then an informational HIGH/MEDIUM report |

### 6.2 Push to main: [`cd.yml`](.github/workflows/cd.yml) and [`deploy.yml`](.github/workflows/deploy.yml)

1. **Version**: `MAJOR.MINOR` from the [`VERSION`](VERSION) file plus the workflow run number as patch, for example `1.0.42`. Every main build gets a unique, increasing semantic version without anyone editing a file; bump `VERSION` for a new minor or major.
2. **Scan gate**: build amd64 locally and run Trivy (fail on CRITICAL) **before** anything is pushed.
3. **Build and push** `linux/amd64` and `linux/arm64` to GHCR with `type=gha` layer cache. Tags: `1.0.42` and `sha-<full commit sha>`. No `latest`.
4. **Supply chain**: BuildKit attaches an SPDX SBOM and SLSA provenance (`mode=max`) to the image, and cosign signs the digest keylessly with the workflow's OIDC identity. Verify with:
   ```bash
   cosign verify ghcr.io/arifulhoque7/devops-task:1.0.42 \
     --certificate-identity-regexp 'https://github.com/arifulhoque7/devops-task/.github/workflows/cd.yml@.*' \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com
   docker buildx imagetools inspect ghcr.io/arifulhoque7/devops-task:1.0.42 --format '{{ json .SBOM }}'
   ```
5. **Deploy to staging** (reusable `deploy.yml`, GitHub environment `staging`):
   - assume the staging deploy role through **GitHub OIDC** (no AWS keys anywhere);
   - run `/usr/local/bin/deploy.sh <image>:<version>@<digest>` on the instance through **SSM Run Command** ([`.github/scripts/ssm-run.sh`](.github/scripts/ssm-run.sh) waits and prints the output). `deploy.sh` pulls the image, swaps the container, smoke tests `/health` up to 20 times and **rolls back automatically** to the previous image if it never gets healthy;
   - **external smoke test** from the runner: `/health` must be 200 and `/` must report the new version. If that fails, the job runs `deploy.sh --rollback` and fails.
6. **Deploy to production**: the same reusable workflow with the `production` environment, which requires a reviewer's approval in GitHub. It only starts after staging succeeded.

The deploy jobs are switched on by the repository variable `DEPLOY_ENABLED=true`, so the build, scan and push part works before the AWS side exists.

### 6.3 Evidence

- Rollback logic exercised locally against a local registry with a deliberately broken image: [`docs/evidence/deploy-rollback-local.txt`](docs/evidence/deploy-rollback-local.txt) (upgrade, failed deploy with automatic rollback, rejection of a non-image argument, manual rollback).
- Alertmanager routing: the exact Discord payload sent when `AppHighErrorRate` fired: [`docs/evidence/alertmanager-discord-payload.txt`](docs/evidence/alertmanager-discord-payload.txt).
- GitHub Actions: [CI run on PR #8](https://github.com/arifulhoque7/devops-task/actions/runs/48938520473) (all three jobs green) and [CD run on `main`](https://github.com/arifulhoque7/devops-task/actions/runs/48938670407): scan, multi-arch build, push to GHCR (`ghcr.io/arifulhoque7/devops-task:1.0.1`, public), SBOM, provenance and cosign signature. The two deploy jobs show as **skipped** because `DEPLOY_ENABLED` is not set: there is no AWS account behind them (see the note in [section 2](#2-requirements-checklist)).

### 6.4 Secrets and variables

There are **no stored secrets**. GHCR uses the automatic `GITHUB_TOKEN`; AWS access uses OIDC.

| Name | Kind | Scope | Value |
|---|---|---|---|
| `DEPLOY_ENABLED` | variable | repository | `true` once Terraform has been applied |
| `AWS_DEPLOY_ROLE_ARN` | variable | environment `staging` / `production` | Terraform output `deploy_role_arn` |
| `AWS_REGION` | variable | environment | e.g. `us-east-1` |
| `EC2_INSTANCE_ID` | variable | environment | Terraform output `instance_id` |
| `APP_URL` | variable | environment | Terraform output `app_url` |

Setup:

```bash
gh variable set DEPLOY_ENABLED --body true
for env in staging production; do
  cd terraform && terraform init -reconfigure -backend-config=envs/$env.s3.tfbackend >/dev/null
  gh variable set AWS_DEPLOY_ROLE_ARN --env $env --body "$(terraform output -raw deploy_role_arn)"
  gh variable set EC2_INSTANCE_ID     --env $env --body "$(terraform output -raw instance_id)"
  gh variable set APP_URL             --env $env --body "$(terraform output -raw app_url)"
  gh variable set AWS_REGION          --env $env --body us-east-1
  cd ..
done
```

Then in **Settings → Environments → production** add required reviewers, and in **Settings → Branches** protect `main` (require the three CI checks and a PR). After the first push, set the GHCR package visibility to public (**Packages → devops-task → Settings**) so the instances can pull without registry credentials.

---

## 7. Infrastructure as code (Terraform)

```text
terraform/
├── bootstrap/            one-time per account: state bucket + GitHub OIDC provider (local state)
├── versions.tf           providers, partial S3 backend
├── variables.tf
├── main.tf               default VPC, security group, EC2, Elastic IP, CloudWatch log group
├── iam.tf                instance role/profile, GitHub deploy role
├── outputs.tf
├── user_data.sh.tftpl    installs Docker, writes /etc/devops-task.env and deploy.sh, starts the app
└── envs/
    ├── staging.tfvars            production.tfvars
    └── staging.s3.tfbackend      production.s3.tfbackend
```

What it creates per environment:

- **EC2** (Amazon Linux 2023, `t3.micro` staging / `t3.small` production) in the default VPC, encrypted gp3 root volume, **IMDSv2 required with hop limit 1** (containers cannot reach the instance credentials), and an Elastic IP.
- **Security group**: inbound TCP 80 only (configurable CIDRs). **No port 22**: shell access is SSM Session Manager. Outbound only 443 and 80.
- **Instance role**: `AmazonSSMManagedInstanceCore` (SSM agent) and an inline policy allowing `logs:CreateLogStream`, `logs:PutLogEvents`, `logs:DescribeLogStreams` on **this environment's log group only**. No registry permissions are needed because the image is public on GHCR.
- **CloudWatch log group** `/devops-task/<env>/app` with retention 7 days (staging) or 30 days (production). The container uses Docker's `awslogs` log driver.
- **GitHub deploy role**: trusted only for `repo:arifulhoque7/devops-task:environment:<env>` tokens, allowed `ssm:SendCommand` with the `AWS-RunShellScript` document **only on instances tagged `App=devops-task` and `Environment=<env>`**, plus reading command results. A staging job cannot touch production even if the workflow is modified, because the role's trust policy checks the GitHub environment.
- **Remote state**: S3 bucket with versioning, encryption, public access block, TLS-only policy and old-version expiry. Locking uses Terraform's **native S3 lock file** (`use_lockfile = true`, Terraform >= 1.10), so no DynamoDB table is needed. Each environment has its own state key.

### Run it

```bash
# 0. credentials for an admin user/role in your account
aws sts get-caller-identity

# 1. once per account
cd terraform/bootstrap
terraform init && terraform apply
# note the state_bucket output, put it into ../envs/*.s3.tfbackend (replace ACCOUNT_ID)

# 2. per environment
cd ..
terraform init -reconfigure -backend-config=envs/staging.s3.tfbackend
terraform plan  -var-file=envs/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
curl "$(terraform output -raw app_url)/health"

# production: same commands with envs/production.*

# 3. clean up
terraform destroy -var-file=envs/staging.tfvars
```

To look at the instance: `aws ssm start-session --target <instance_id>`, then `sudo docker ps`, `sudo cat /var/log/user-data.log`, `cat /opt/devops-task/current`. Logs: `aws logs tail /devops-task/staging/app --follow`.

The `app_image` variable is only the image for the first boot. After that the CD pipeline owns the running version; `lifecycle.ignore_changes` on `user_data` and `ami` stops an unrelated `terraform apply` from replacing the instance.

### Offline tests

No AWS account was available (see the note in [section 2](#2-requirements-checklist)), so instead of plan and apply logs the configuration is tested with `terraform test` and a mocked AWS provider ([`terraform/tests/environments.tftest.hcl`](terraform/tests/environments.tftest.hcl)). It plans staging and production and fails if: IMDSv2 is not required, the root volume is unencrypted, any inbound rule other than TCP 80 exists, outbound is wider than 443/80, the log group name or retention is wrong for the environment, the instance role can do more than write logs, the deploy role trusts anything but this repository's matching GitHub environment, or user data does not start the image with CloudWatch logging. A third run checks that an unknown environment name is rejected. I checked that the tests catch real mistakes by breaking IMDSv2 and opening port 22: both runs failed. CI runs these tests on every pull request.

```bash
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform test
```

```text
tests/environments.tftest.hcl... in progress
  run "staging"... pass
  run "production"... pass
  run "rejects_unknown_environment"... pass
tests/environments.tftest.hcl... tearing down
tests/environments.tftest.hcl... pass

Success! 3 passed, 0 failed.
```

---

## 8. Kubernetes

### 8.1 Run it on k3d

k3d runs k3s in Docker and ships the Traefik ingress controller and metrics-server, so the Ingress and the HPA work with no extra installs.

```bash
k3d cluster create --config k8s/k3d-cluster.yaml     # 1 server, 2 agents, Ingress on localhost:8081

docker build --build-arg VERSION=1.0.0 -t devops-task:1.0.0 .
docker build --build-arg VERSION=1.1.0 -t devops-task:1.1.0 .
k3d image import devops-task:1.0.0 devops-task:1.1.0 -c devops-task

cp k8s/secret.env.example k8s/secret.env               # git-ignored; put the real value here
kubectl apply -k k8s/
kubectl -n devops-task rollout status deploy/devops-task

curl http://devops-task.localhost:8081/                  # through Traefik
# port-forward alternative:
kubectl -n devops-task port-forward svc/devops-task 8082:80 & curl localhost:8082/
```

Clean up: `k3d cluster delete devops-task`.

### 8.2 What is in the manifests

- **Deployment**: 2 replicas, `RollingUpdate` with `maxSurge: 1, maxUnavailable: 0`, `minReadySeconds: 5`, readiness probe (every 5 s, 2 failures) and liveness probe (every 10 s, 3 failures) on `/health`, requests `50m/32Mi`, limits `250m/128Mi`.
- **Clean termination**: a `preStop` sleep of 5 s keeps the pod serving while it is removed from the Service and Ingress endpoints; then SIGTERM triggers the app's drain. This is what makes the rollout below lose zero requests.
- **Security context**: `runAsNonRoot`, UID/GID 65532, `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, all capabilities dropped, `RuntimeDefault` seccomp, no service account token mounted. The namespace **enforces the `restricted` Pod Security Standard**, so the API server would reject a pod that loosened any of this.
- **ConfigMap and Secret** are generated by Kustomize with a content hash in the name: changing a value rolls the pods automatically.
- **HPA** (2 to 6 pods at 70% CPU of the request, 2-minute scale-down stabilization) and a **PodDisruptionBudget** (`minAvailable: 1`) for node drains.

**Secrets approach**: no secret is committed. `k8s/secret.env` is git-ignored and `secretGenerator` turns it into a Secret at apply time; the committed `secret.env.example` documents the keys. In a real cluster I would not keep secrets in files at all: see 8.5.

### 8.3 Zero-downtime rolling update and rollback

[`k8s/demo-rollout.sh`](k8s/demo-rollout.sh) sends a request through the Ingress every 50 ms while it updates the image to 1.1.0 and then runs `kubectl rollout undo`, and counts any response that is not 200. Full output: [`docs/evidence/k8s-rollout-and-undo.txt`](docs/evidence/k8s-rollout-and-undo.txt). Abridged:

```text
$ curl -s http://devops-task.localhost:8081/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

$ kubectl -n devops-task set image deploy/devops-task app=devops-task:1.1.0
deployment.apps/devops-task image updated

$ kubectl -n devops-task rollout status deploy/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
requests during rolling update to 1.1.0: 205, non-200: 0

$ curl -s http://devops-task.localhost:8081/
{"message":"Hello from DevOps Task!","status":"running","version":"1.1.0"}

$ kubectl -n devops-task rollout history deploy/devops-task
REVISION  CHANGE-CAUSE
1         initial deploy devops-task:1.0.0
2         set image devops-task:1.1.0

$ kubectl -n devops-task rollout undo deploy/devops-task
deployment.apps/devops-task rolled back

$ kubectl -n devops-task rollout status deploy/devops-task --timeout=180s
deployment "devops-task" successfully rolled out
requests during rollout undo: 206, non-200: 0

$ curl -s http://devops-task.localhost:8081/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

$ kubectl -n devops-task rollout history deploy/devops-task
REVISION  CHANGE-CAUSE
2         set image devops-task:1.1.0
3         initial deploy devops-task:1.0.0
```

`kubectl set image` is used here because the brief asks for an imperative demo. In a real workflow the tag is changed in `kustomization.yaml` (`images:`) and applied by CI or GitOps, so git stays the source of truth; `rollout undo` warns about exactly this drift.

### 8.4 Autoscaling

```text
$ kubectl -n devops-task get hpa
NAME          REFERENCE                TARGETS       MINPODS   MAXPODS   REPLICAS
devops-task   Deployment/devops-task   cpu: 2%/70%   2         6         2
```

### 8.5 What changes on EKS in production

| Concern | Local (k3d) | EKS production |
|---|---|---|
| Ingress | Traefik, plain HTTP | AWS Load Balancer Controller creating an ALB (Ingress or Gateway API), ACM certificate for TLS, WAF in front, `external-dns` for the Route 53 record |
| Secrets | git-ignored `secret.env` | AWS Secrets Manager synced by External Secrets Operator (or the Secrets Store CSI driver); EKS envelope encryption of Secrets with KMS |
| AWS access from pods | none | IAM Roles for Service Accounts or EKS Pod Identity: one role per service account, no node-wide credentials |
| Node scaling | fixed 2 agents | Karpenter (or Cluster Autoscaler) with managed node groups across 3 AZs; HPA scales pods, Karpenter adds nodes |
| Availability | single machine | `topologySpreadConstraints` across zones, PDB as here, at least 3 replicas in production |
| Images | `k3d image import` | ECR with immutable tags and scan on push, admission policy (Kyverno or Gatekeeper) that only admits signed images from our registry |
| Delivery | `kubectl apply -k` | GitOps (Argo CD or Flux) watching a Kustomize overlay or Helm chart per environment; Argo Rollouts for canaries driven by Prometheus metrics |
| Network | open | NetworkPolicies (default deny, allow from the ingress controller), VPC CNI with security groups for pods where needed |
| Observability | compose stack | kube-prometheus-stack or Amazon Managed Prometheus/Grafana, Loki or CloudWatch Container Insights, ServiceMonitor for the app |

---

## 9. Observability

### 9.1 Components

| Component | Image | Role |
|---|---|---|
| Prometheus | `prom/prometheus:v3.17.0` | scrapes app, Node Exporter, cAdvisor, Alertmanager and itself every 15 s; evaluates alert rules; **retention 15 days or 2 GB**, whichever comes first |
| Alertmanager | `prom/alertmanager:v0.35.1` | groups, inhibits and routes alerts to Discord |
| Loki | `grafana/loki:3.7.11` | log storage, TSDB schema v13 on the local filesystem, **retention 7 days** (compactor) |
| Grafana Alloy | `grafana/alloy:v1.22.1` | discovers all containers through the Docker API, tails their logs, parses the app's JSON, pushes to Loki |
| Node Exporter | `prom/node-exporter:v1.13.1` | host CPU, memory, disk, network, load |
| cAdvisor | `ghcr.io/google/cadvisor:v0.61.1` | per-container CPU, memory (and limits), network |
| Grafana | `grafana/grafana:13.3.3` | dashboards; data sources and dashboards provisioned from files |

### 9.2 Metrics

[`monitoring/prometheus/prometheus.yml`](monitoring/prometheus/prometheus.yml) scrapes `app:8080`, `node-exporter:9100`, `cadvisor:8080`, `alertmanager:9093` and Prometheus itself over the internal Docker network. cAdvisor is started with `--store_container_labels=false` and a whitelist of only the compose service and project labels, and with unused metric groups disabled, so container labels do not turn into hundreds of extra Prometheus label values.

### 9.3 Logs and label choices

[`monitoring/alloy/config.alloy`](monitoring/alloy/config.alloy):

1. `discovery.docker` lists every container through the read-only Docker socket.
2. Relabeling turns the compose service and project into the `service` and `project` labels.
3. `loki.source.docker` tails every container's stdout/stderr.
4. For `service="app"` only, `stage.json` parses the log line, `level` (lower-cased) becomes a **label**, and `path` and `status` become **structured metadata**.

| Field | Stored as | Why |
|---|---|---|
| `service` | label | about 8 values; the first thing every query filters on |
| `project` | label | 1 value per compose project; separates stacks on a shared host |
| `level` | label | 4 values; "show me errors" is the most common query and should not scan all lines |
| `path` | structured metadata | bounded today, but unbounded in general (IDs in URLs, scanners); as a label it would create a stream per path |
| `status` | structured metadata | about 10 values but multiplies with every other label; filtering at query time is enough |
| `duration_ms`, `remote_addr`, `user_agent` | inside the line (`\| json`) | high cardinality; only needed when reading individual requests |

Loki indexes labels and creates one stream per unique label set, so every label multiplies the number of streams. With these choices the app produces at most `1 × 1 × 4 = 4` streams. Structured metadata and `| json` keep everything else filterable, for example:

```logql
{service="app", level="error"} | path="/error"
{service="app"} | json | status >= 500 | line_format "{{.method}} {{.path}} {{.status}} {{.duration_ms}}ms"
sum by (path) (count_over_time({service="app", level="error"} | json [5m]))
```

### 9.4 Provisioning as code

- [`monitoring/grafana/provisioning/datasources/datasources.yml`](monitoring/grafana/provisioning/datasources/datasources.yml): Prometheus, Loki and Alertmanager with fixed UIDs (the dashboards refer to them by UID).
- [`monitoring/grafana/provisioning/dashboards/dashboards.yml`](monitoring/grafana/provisioning/dashboards/dashboards.yml): loads every JSON file in [`monitoring/grafana/dashboards/`](monitoring/grafana/dashboards/) into a "DevOps Task" folder; UI edits are disabled so the repository stays the source of truth.

### 9.5 Dashboards

**Application** ([`application.json`](monitoring/grafana/dashboards/application.json)): request rate, 5xx error ratio, p95 latency, instances up, running version, error log count; request rate by route and status; errors per route; latency p50/p95/p99; log volume by level from Loki; and two **Loki log panels directly under the metrics** (errors and warnings, and all logs with level and path filters). A deploy annotation marks when a new version appears.

![Application dashboard](docs/screenshots/application-dashboard.png)

**Host** ([`host.json`](monitoring/grafana/dashboards/host.json)): CPU busy, memory used, root disk, load per CPU, uptime; CPU by mode; memory breakdown; disk usage for every mounted filesystem; disk I/O; network traffic; load average.

![Host dashboard](docs/screenshots/host-dashboard.png)

**Containers** ([`containers.json`](monitoring/grafana/dashboards/containers.json)): CPU per container in cores and relative to its CPU limit; memory working set per container; **memory relative to the configured limit** (time series and bar gauge); network per container.

![Containers dashboard](docs/screenshots/containers-dashboard.png)

### 9.6 Alerts

[`monitoring/prometheus/alerts.yml`](monitoring/prometheus/alerts.yml), routed by [`alertmanager.yml`](monitoring/alertmanager/alertmanager.yml) to Discord (critical alerts repeat hourly, warnings every 4 hours; `AppInstanceDown` inhibits the error-rate and latency alerts for the same outage).

| Alert | Condition | `for` | Severity | Reasoning |
|---|---|---|---|---|
| `AppInstanceDown` | `up{job="app"} == 0` | 1m | critical | 4 failed scrapes in a row. Long enough to ride out one slow scrape or a container restart, short enough that a real outage pages within about 2 minutes. |
| `AppHighErrorRate` | 5xx ratio > 5% over 5m **and** > 0.1 req/s | 5m | critical | 5% means one request in twenty is failing, which users notice. The traffic guard stops 1 failed request out of 3 at night from paging anyone. Over 5m + 5m a short blip during a deploy does not fire; a broken release does. |
| `AppHighLatencyP95` | p95 > 500 ms over 5m | 10m | warning | The service normally answers in about 1 ms, so 500 ms means something is wrong (CPU throttling, a dependency). Warning only: slow is bad, but not an outage. |
| `HostDiskUsageHigh` | any real filesystem > 80% | 15m | warning | 80% leaves room to act before writes fail at 100% (Docker images and logs grow in steps). 15m ignores short spikes from image pulls or log rotation. |
| `HostHighCpuUsage` | CPU busy > 90% | 15m | warning | Burstable instances (t3) run out of CPU credits under sustained load; 15 minutes separates that from a build or deploy spike. |
| `ContainerMemoryNearLimit` | working set > 90% of the container's memory limit | 5m | warning | At 100% the kernel OOM-kills the container. 90% for 5 minutes is a trend, not a GC spike, and leaves time to raise the limit or find the leak. Containers without a limit are excluded. |

The Containers dashboard caught a real sizing issue while I built the stack: Grafana 13 settles at about 400 MB, which was 88% of the 256 MB limit I started with (the alert would have fired permanently), so its limit is now 768 MB.

`AppHighErrorRate` firing after the error burst used for the screenshots:

![Alert firing](docs/screenshots/alert-firing.png)

### 9.7 Hygiene and security

- **Credentials**: Grafana admin user and password come from `.env` via `${GRAFANA_ADMIN_PASSWORD:?...}`; Compose refuses to start if they are missing. The Discord webhook URL is passed to Alertmanager as a Compose secret (a file under `/run/secrets`, read with `webhook_url_file`), never written into the config. Sign-up and analytics reporting are disabled.
- **Network**: all monitoring services sit on the `monitoring` network, declared `internal: true` (no outbound route and nothing published). Grafana is the only monitoring service with a host port, bound to **127.0.0.1:3000** only. The app is on both networks because it must be reachable on 8080. Alertmanager additionally joins the default network purely for outbound HTTPS to Discord; it publishes no port.
- **Pinned versions**: every image has an explicit version tag; the app's base images are pinned by digest as well.
- **Host access granted to the collectors**:

| Service | Mount or privilege | Why it is needed |
|---|---|---|
| Node Exporter | `/proc:/host/proc:ro`, `/sys:/host/sys:ro` | host CPU, memory, network and disk statistics |
| Node Exporter | `/:/host/root:ro` | filesystem usage of the host's mounts |
| Node Exporter | `pid: host` | see host processes and network namespaces, not the container's own |
| Node Exporter | read-only rootfs, `cap_drop: ALL`, `no-new-privileges` | it needs no write access and no capabilities |
| cAdvisor | `privileged: true`, `/dev/kmsg` | reading all cgroups and OOM events from the kernel log; cAdvisor does not work fully without it |
| cAdvisor | `/:/rootfs:ro`, `/sys:/sys:ro`, `/var/lib/docker:ro`, `/dev/disk:ro` | container filesystems, cgroup statistics and disk devices |
| cAdvisor | `/var/run/docker.sock:ro`, `/run/containerd/containerd.sock:ro` | container names and labels (Docker) and the container list (containerd). Only these two sockets are mounted, not all of `/var/run` |
| Alloy | `/var/run/docker.sock:ro` | container discovery and log tailing |

The Docker socket is effectively root on the host even when mounted read-only (`:ro` only stops replacing the socket file, not API calls), so it is mounted only into Alloy and cAdvisor, which are internal and expose nothing. On a production host I would put a socket proxy (for example `tecnativa/docker-socket-proxy`) in front that allows only the read endpoints they use. Node Exporter's mount uses no `rslave` propagation because Docker Desktop rejects it on `/`; on a Linux server add `,rslave` so mounts created later are visible.

### 9.8 Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Confirm and size it** on the Application dashboard. The *Error ratio (5xx)* stat turns red and *Errors per second by route* shows which route the 5xx come from (here `/error`). Check *Request rate by route and status*: if total traffic jumped at the same time, it may be load; if traffic is flat and only errors rose, something broke.
2. **Check whether it lines up with a deploy.** The purple deploy annotation and the *Running version* stat show if a new version went out just before the spike. If yes, roll back first and investigate after ([section 12](#12-deployment-and-rollback-strategy)).
3. **Read the failing requests** in the *App errors and warnings* log panel right below, which shows the same time range. Expand a line to see `method`, `path`, `status`, `duration_ms` and `version`. Narrow down with the `level` and `path` variables, or open Explore with
   `{service="app", level="error"} | json | status >= 500`.
   The *Log lines by level* panel shows whether error logs rose together with the 5xx metric.
4. **Rule out resource problems** on the Containers dashboard: is the app near its memory limit (OOM kills cause restarts and 502s), or pinned at its CPU limit (throttling causes timeouts)? *Instances up* on the Application dashboard and a restart in *Memory working set* show crash loops.
5. **Rule out the host** on the Host dashboard: a full disk, CPU saturation or memory pressure affects every container at once.
6. **Fix or roll back**, then watch the error ratio return to zero and the `AppHighErrorRate` alert resolve (Alertmanager sends a resolved message to Discord).

In the screenshots above, the cause is clear within a minute: errors come only from `GET /error`, the logs say `"status":500` on that path, resources are normal, and no deploy happened. That endpoint fails on purpose.

---

## 10. Linux health script

[`scripts/system_health.sh`](scripts/system_health.sh) is written for production hosts (Linux with `/proc`, GNU `df` and procps `ps`; no `jq` needed).

```text
$ scripts/system_health.sh --help
Usage: system_health.sh [options]

Options:
  --cpu N          CPU usage warning threshold in percent      (default 90)
  --mem N          Memory usage warning threshold in percent   (default 85)
  --disk N         Disk usage warning threshold in percent     (default 80)
  --cpu-crit N     CPU usage critical threshold in percent     (default 98)
  --mem-crit N     Memory usage critical threshold in percent  (default 95)
  --disk-crit N    Disk usage critical threshold in percent    (default 90)
  --json           Print and log the entry as one JSON object per line
  --log-file PATH  Log file (default: health_log.txt next to the script, or $HEALTH_LOG_FILE)
  --max-size BYTES Rotate the log when it grows past this size (default 1048576)
  --keep N         Rotated log files to keep (default 5)
  -h, --help       Show this help
```

- **Collects** CPU usage (two `/proc/stat` samples one second apart), memory used (`MemAvailable`, so page cache counts as free), usage of every real mounted filesystem (pseudo filesystems excluded), load average, and the top 5 processes by resident memory.
- **Logs** a timestamped entry to `health_log.txt` (text block, or one JSON object per line with `--json`) and prints it.
- **Thresholds** per metric with warning and critical levels; every exceeded threshold prints a `[WARNING] ...` line (with "(critical)" when the critical level is crossed), also on stderr so cron mail and journald pick it up.
- **Exit codes**: `0` healthy, `1` warning, `2` critical, `3` unknown (bad arguments or a metric could not be read), the Nagios convention that most monitoring tools understand.
- **Rotation**: before writing, if the log is larger than `--max-size` it is rotated to `.1`, `.2`, ... keeping `--keep` files.
- **Webhook (bonus)**: if `HEALTH_WEBHOOK_URL` is set, warnings and criticals are posted to it (the payload works for both Slack and Discord). A failed delivery is reported but does not change the exit code.
- Input is validated (percentages 1-100, warning <= critical), `set -euo pipefail`, shellcheck clean.

Example (inside a Debian 13 container):

```text
$ scripts/system_health.sh
=== 2026-12-12T05:19:43Z 8f90bb344b04 status=healthy ===
CPU usage:    1% (warn 90%, crit 98%)
Memory usage: 21% (warn 85%, crit 95%)
Load average: 0.77 0.67 0.36 (1m 5m 15m)
Disk usage (warn 80%, crit 90%):
  /etc/hosts                       6%
  /opt/system_health.sh           59%
Top 5 processes by memory:
  PID      RSS_KB     MEM%   COMMAND
  3150     3192       0.0    bash
  ...

$ scripts/system_health.sh --disk 1 >/dev/null; echo "exit=$?"
[WARNING] Disk /etc/hosts usage 7% >= 1%
[WARNING] Disk /opt/system_health.sh usage 60% >= 1%
exit=1

$ scripts/system_health.sh --mem 1 --mem-crit 1 >/dev/null; echo "exit=$?"
[WARNING] Memory usage 34% >= 1% (critical)
exit=2

$ scripts/system_health.sh --json | jq -c '{status, cpu_percent, memory_percent, load_average}'
{"status":"healthy","cpu_percent":1,"memory_percent":21,"load_average":{"1m":0.77,"5m":0.67,"15m":0.36}}
```

### Run it every 5 minutes

systemd (preferred: journald logging, no overlapping runs, sandboxing):

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/system_health.service scripts/system_health.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system_health.timer
systemctl list-timers system_health.timer
journalctl -u system_health.service -n 20
```

The service runs as a transient unprivileged user (`DynamicUser=yes`) with a read-only system (`ProtectSystem=strict`) and writes only to `/var/log/system_health/`. Exit codes 1 and 2 are treated as results, not unit failures. An optional webhook URL goes into the root-only `/etc/system_health.env`.

cron alternative ([`scripts/system_health.cron`](scripts/system_health.cron), copy to `/etc/cron.d/system_health`):

```cron
*/5 * * * * root flock -n /run/system_health.lock /usr/local/bin/system_health.sh --json --log-file /var/log/system_health/health_log.txt >/dev/null
```

---

## 11. Design decisions

**Go for the service.** A static Go binary needs no runtime in the image, which gives a 15 MB image on distroless static, starts in milliseconds (fast rollouts and probes) and cross-compiles to arm64 without emulation. The standard library covers HTTP, JSON logging (`log/slog`) and signal handling, so the only dependency is the Prometheus client.

**Distroless vs Alpine.** Distroless static has no shell or package manager, so there is less to patch and nothing for an attacker to use after a compromise, and Trivy usually reports zero OS findings. The cost is debuggability: no `sh` in the container. That is acceptable because the app logs everything it does, `kubectl debug` / `docker debug` can attach a tool container when needed, and the health check is built into the binary. Alpine would be the choice if the app needed a shell at runtime or musl-specific behaviour.

**EC2 vs ECS vs EKS.** The brief asks for EC2, and for one small stateless container it is the cheapest and simplest target to reason about. In production I would pick **ECS on Fargate** for this service: no hosts to patch, rolling and blue/green deploys with ALB health checks and automatic rollback built in, IAM task roles and native CloudWatch logs. **EKS** pays off when there are many services and the team wants the Kubernetes ecosystem (operators, GitOps, Argo Rollouts); its control plane alone costs about $73 per month and it needs people who run Kubernetes.

**GHCR vs ECR.** GHCR works with the built-in `GITHUB_TOKEN` (no secrets, no AWS needed for the build part), and a public image means the instances need no registry permissions at all, which keeps the instance role to logs and SSM. For a private, production image I would use ECR: immutable tags, scan on push, pull permission scoped to the repository in the instance role, and VPC endpoints so pulls never leave AWS.

**Tagging.** Every build gets `MAJOR.MINOR.<run number>` (semantic version for humans and changelogs) and `sha-<commit>` (traceability back to the exact source). There is no `latest`: a mutable tag makes it impossible to know what is running and breaks rollback. Deploys go one step further and use `tag@digest`, so the instance pulls exactly the bits that were scanned and signed even if someone re-pushes a tag.

**SSM instead of SSH.** No inbound port 22, no SSH keys to rotate or leak, every command is authorized by IAM (scoped to the environment's instances) and logged in CloudTrail and the SSM command history.

**Deploy logic on the host.** `deploy.sh` lives on the instance (installed by user data) and does pull, swap, smoke test and rollback locally, so a rollback still works if the GitHub runner loses connection half-way. The pipeline adds an external smoke test because "healthy on localhost" does not prove the security group, Elastic IP and port mapping are right.

**Secrets.** Nothing secret is in git or in GitHub secrets: AWS through OIDC, GHCR through `GITHUB_TOKEN`, Grafana and Discord through a git-ignored `.env`, the Kubernetes secret through a git-ignored env file (Secrets Manager in production).

**Log labels.** Only bounded, frequently filtered fields are Loki labels (`service`, `project`, `level`); everything else is structured metadata or parsed at query time. See [section 9.3](#93-logs-and-label-choices).

**One compose file with a profile** instead of a second file: `docker compose up` stays the simple "just the app" command from Step 1, and `--profile monitoring` adds the stack with the same networks and names.

**Native S3 state locking** instead of a DynamoDB table: Terraform 1.10 added lock files in S3 and DynamoDB locking is deprecated, so this is one resource less.

---

## 12. Deployment and rollback strategy

**How a release reaches production**

1. Work happens on a branch; the PR runs CI (lint, tests with coverage gate, IaC and config checks, image build, smoke test, Trivy). `main` is protected: CI green and a review required.
2. Merge to `main` builds the multi-arch image once, scans it again before pushing, pushes it with immutable tags, signs it and attaches the SBOM.
3. The same digest goes to **staging** automatically: on-host smoke test, then external smoke test of `/health` and the reported version.
4. **Production** waits for a reviewer's approval in the GitHub `production` environment, then deploys the identical digest with the same checks. Nothing is rebuilt between environments.
5. After the deploy, watch the Application dashboard (the deploy annotation marks the release) and the alerts for the next minutes.

**How to roll back**

| Situation | What happens / what to do |
|---|---|
| New container never gets healthy | `deploy.sh` rolls back to the previous image automatically (exit 1, job fails, nothing to do) |
| Healthy on the host but not reachable from outside | the workflow runs `deploy.sh --rollback` over SSM automatically |
| Problem found later (errors, latency) | re-run the deploy workflow of the last good version (GitHub Actions → CD → that run → "Re-run jobs"), or run `deploy.sh --rollback` through SSM: `aws ssm send-command --instance-ids <id> --document-name AWS-RunShellScript --parameters 'commands=["/usr/local/bin/deploy.sh --rollback"]'` |
| Kubernetes | `kubectl rollout undo deploy/devops-task` (or revert the tag in git with GitOps) |
| Bad infrastructure change | `terraform apply` the previous commit; state history is kept in the versioned S3 bucket |

**Known limit of the EC2 setup**: with one instance, swapping the container takes a few seconds of downtime per deploy. Zero-downtime on EC2 needs two instances behind an ALB (or an Auto Scaling group with instance refresh); the Kubernetes deployment already shows zero-downtime rolling updates.

---

## 13. Security considerations

**Secrets management**
- No long-lived credentials anywhere: GitHub to AWS through OIDC (role trust bound to repository and GitHub environment), instance to AWS through the instance profile, GHCR through the per-run `GITHUB_TOKEN`.
- Local secrets (`.env`, `k8s/secret.env`) are git-ignored and committed only as `*.example`; the Discord URL reaches Alertmanager as a Compose secret file; the app logs only whether `API_KEY` is set.
- Production path: AWS Secrets Manager or SSM Parameter Store (SecureString) read by the instance role, External Secrets Operator on EKS.

**Image security**
- Distroless, non-root, no shell, read-only root filesystem and all capabilities dropped at runtime (compose, EC2 `docker run` and Kubernetes).
- Trivy fails the PR and the release on CRITICAL vulnerabilities; the IaC scan fails on HIGH/CRITICAL misconfigurations. Two accepted findings are suppressed inline with the reason next to the code (`trivy:ignore` for open egress on 443/80 and SSE-S3 instead of a KMS key).
- Base images pinned by digest, actions pinned by commit SHA, Dependabot for updates.
- Images are signed with cosign (keyless) and carry an SBOM and provenance, so the origin of a running image can be verified.

**IAM**
- Instance role: SSM agent permissions plus writing to one log group. No registry or other AWS access.
- Deploy role: `ssm:SendCommand` only with `AWS-RunShellScript`, only on instances tagged with this project and environment, and only assumable by this repository's jobs in the matching GitHub environment.
- IMDSv2 required with hop limit 1: containers cannot steal the instance credentials.
- The deploy script validates its argument against an image-reference pattern before using it.

**Network exposure**
- EC2: inbound TCP 80 only, no SSH; outbound 443/80 only.
- Monitoring stack: internal Docker network, only Grafana published and only on `127.0.0.1`.
- Kubernetes: ClusterIP Service behind the Ingress, `restricted` Pod Security enforced.
- Not done yet (listed in section 15): TLS on the EC2 endpoint and NetworkPolicies.

---

## 14. AWS cost estimate

Rough monthly cost in `us-east-1` with on-demand prices (730 hours), excluding tax and the free tier. Check with the AWS Pricing Calculator before relying on it.

**As built (one instance per environment)**

| Item | Staging | Production |
|---|---|---|
| EC2 (`t3.micro` / `t3.small`) | $7.59 | $15.18 |
| EBS gp3 20 GB | $1.60 | $1.60 |
| Public IPv4 (Elastic IP) | $3.65 | $3.65 |
| CloudWatch Logs (about 2 / 5 GB ingested, 7 / 30 days kept) | $1.00 | $2.65 |
| SSM, IAM, OIDC | $0 | $0 |
| S3 state bucket, data transfer (first 100 GB out free) | under $0.10 | under $0.10 |
| **Total** | **about $14** | **about $23** |

**What I would run for real production (highly available)**

| Item | Monthly |
|---|---|
| 2 × `t3.small` in two AZs (Auto Scaling group) | $30.40 |
| Application Load Balancer (fixed + about 1 LCU) | $22.30 |
| 2 × EBS gp3 20 GB | $3.20 |
| CloudWatch Logs + a few alarms | $5 |
| Route 53 hosted zone, ACM certificate | $0.50 |
| **Total** | **about $61** |

Private subnets would add a NAT gateway (about $33 per month each plus $0.045 per GB) or interface VPC endpoints (about $7.30 per endpoint per AZ). Running the same service on ECS Fargate (2 × 0.25 vCPU / 0.5 GB) costs about $18 for compute plus the same ALB, and EKS adds $73 for the control plane before any nodes. Savings Plans or reserved instances cut the EC2 part by roughly 30 to 40% for steady load.

---

## 15. What I would improve with more time

- **Zero-downtime on EC2**: Auto Scaling group behind an ALB with instance refresh (or ECS with blue/green through CodeDeploy), instead of one instance per environment.
- **TLS** everywhere public: ALB with ACM, HTTP to HTTPS redirect.
- **Private networking**: private subnets with VPC endpoints for SSM, CloudWatch Logs and ECR, removing the open egress rules.
- **ECR** with immutable tags and a pull-through cache, plus **signature verification at deploy** (`cosign verify` in `deploy.sh`, Kyverno policy on Kubernetes).
- **Helm chart** with staging and production values, and **GitOps** (Argo CD) for the cluster, with **canary releases** (Argo Rollouts) gated on the Prometheus error-rate query used by the alert.
- **NetworkPolicies** (default deny) and a **Docker socket proxy** for Alloy and cAdvisor.
- **Tracing** with OpenTelemetry and Tempo, linked from log lines through a trace ID.
- **SLOs** (availability and latency) with multi-window burn-rate alerts instead of fixed thresholds.
- **Terraform**: split into modules, add `tflint`/`checkov`, run `terraform plan` on PRs and post it as a comment, and apply from CI with a separate plan role.
- **Ansible** playbook for host hardening (CIS basics, unattended security updates, auditd) and installing the health script and its timer.
- **Integration tests** of the whole compose stack in CI (start it, generate errors, assert the alert fires and the logs reach Loki).

---

## 16. Use of AI tools

I used an AI coding assistant (Claude Code) during this task: to scaffold files, look up configuration syntax for tools I use less often (Alloy's configuration language, cAdvisor flags, Trivy ignore comments), and to review my scripts and IAM policies. Every component was run and checked locally (unit tests, container build and scan, the full monitoring stack, the k3d rollout and rollback, the deploy script's rollback path, the health script in a Linux container, Terraform validation and the IaC scan), and I can explain every file and every decision in this repository.
