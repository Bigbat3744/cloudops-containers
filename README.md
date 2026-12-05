# cloudops-containers

A small Python (FastAPI) service, containerised with Docker, stored in **Amazon ECR** and deployed to **Amazon ECS Fargate** behind an Application Load Balancer, and to **Kubernetes** (kind). All AWS infrastructure is defined in Terraform. GitHub Actions tests, scans and pushes every change to `master` using OIDC, with no stored AWS keys.

```
          my IP only (port 80)
 Browser ─────────────────────▶ Application Load Balancer  (2 Availability Zones)
                                        │  port 8000, ALB security group only
                                        ▼
                          ┌──────── ECS Fargate service ────────┐
                          │  task (ARM64)        task (ARM64)   │  desired count 2
                          └──────────────┬──────────────────────┘
                                         │ pull image / send logs (HTTPS)
                                         ▼
                              Amazon ECR        CloudWatch Logs
```

| Endpoint | Returns |
|---|---|
| `GET /health` | `{"status": "ok"}`, used by the container health check |
| `GET /` | Service name, version, the container's hostname and the current time |

The hostname shows which container answered a request. This matters once several copies are running behind a load balancer.

## Run locally

Run the tests without Docker first:

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
pytest -q
```

Build and run the container:

```bash
docker build -t cloudops-containers:0.1.0 .
docker run -d --name cc -p 8000:8000 -e APP_VERSION=0.1.0 cloudops-containers:0.1.0

curl localhost:8000/health
curl localhost:8000/
docker ps            # STATUS shows "(healthy)" after about 30 seconds
docker logs cc
docker exec cc whoami   # appuser, not root

docker rm -f cc      # clean up
```

The image is built as `arm64` on Apple Silicon. That matches ARM64 (Graviton) Fargate tasks, which cost less than x86 tasks.

## Registry (Amazon ECR)

The registry is defined in Terraform in [`infra/`](infra/), with remote state in S3 and native state locking.

| Setting | Why |
|---|---|
| `image_tag_mutability = "IMMUTABLE"` | Once a tag such as `0.1.1` is pushed, it can't be overwritten, so a tag always points to the same code and rollbacks can be trusted |
| `scan_on_push = true` | Every image is checked for known vulnerabilities (CVEs) as soon as it's pushed |
| Lifecycle policy | Keeps only the 10 most recent images, so storage costs don't build up |
| `AES256` encryption | Images are encrypted at rest |
| `force_delete = true` | Lab setting, so `terraform destroy` works while images exist. In production I'd leave this off |

### Deploy the registry and push an image

```bash
cd infra
terraform init -backend-config=backend.hcl   # backend.hcl is gitignored
terraform plan
terraform apply
cd ..

REGION=eu-west-2
REPO_URL=$(terraform -chdir=infra output -raw repository_url)

aws ecr get-login-password --region $REGION \
  | docker login --username AWS --password-stdin ${REPO_URL%/*}

docker buildx build \
  --platform linux/arm64 \
  --provenance=false \
  --sbom=false \
  -t $REPO_URL:0.1.2 \
  --pull --push .
```

`--provenance=false --sbom=false` makes Buildx push a single image manifest instead of an OCI image index, which ECR basic scanning needs. See troubleshooting #5 below.

### Vulnerability scan and triage

| Tag | Critical | High | Medium | Undefined |
|---|---|---|---|---|
| 0.1.1 | 0 | 0 | 1 | 1 |
| 0.1.2 | 0 | 0 | 1 | 0 |

Both findings are in base image OS packages (Debian trixie), not in the app's Python libraries.

| CVE | Package | Severity | What it is | Decision |
|---|---|---|---|---|
| CVE-2026-124851 | `libzstd` 1.5.7+dfsg-1 | Undefined (published 24 Nov 2026, not yet scored) | Information disclosure: crafted compressed data can leak an internal buffer through decompressed output | **Fixed.** Debian released a patched package (`1.5.7+dfsg-1+deb13u1`, DSA-6657-1). I added `apt-get upgrade` to the Dockerfile so every build installs pending OS security updates, rebuilt as `0.1.2` and confirmed the patched version with `dpkg -s libzstd1` |
| CVE-2026-91094 | `dpkg` 1.22.22 | Medium | Directory traversal when unpacking Debian 3.0 (quilt) *source* packages | **Accepted risk.** Debian marks it as a minor issue for trixie, with no security update planned. The container never unpacks source packages, so the vulnerable code path isn't reachable. I'll recheck on each rebuild |

How I triage scan findings:
1. Is the package in the OS or in the app's dependencies?
2. Is there a fixed version for this OS release? If so, rebuild or patch.
3. If not, is the vulnerable code path reachable in this container? Document the decision either way.

## Deployment (Amazon ECS Fargate)

The service lives in its own Terraform stack, [`infra/service/`](infra/service/), with a separate state file. I can destroy the service to save money without touching the registry or its images.

| Component | Choice | Why |
|---|---|---|
| Compute | ECS Fargate, `ARM64`, 0.25 vCPU / 512 MB | No servers to manage. Graviton costs less, and matches the image built on Apple Silicon |
| Scaling | 2 tasks | If one task stops, the other keeps serving while ECS replaces it |
| Load balancer | Application Load Balancer across 2 Availability Zones | Spreads traffic across tasks and only routes to tasks that pass `/health` |
| Target type | `ip` | Each Fargate task has its own network interface, so the ALB targets task IPs |
| Deployments | Circuit breaker with rollback, `wait_for_steady_state` | A release that keeps failing rolls back automatically, and `terraform apply` fails instead of reporting success |
| Logs | CloudWatch Logs, 7-day retention | Central logs from every task, without paying to keep them forever |
| IAM | Task execution role only, no task role | ECS needs to pull the image and write logs. The app calls no AWS APIs, so it gets no AWS permissions |

### Network security

- The ALB accepts HTTP **only from my IP address** (`allowed_cidr`, kept in a gitignored `terraform.tfvars`).
- Tasks accept traffic on port 8000 **only from the ALB's security group**, so nothing can reach a task directly.
- Tasks can only make outbound HTTPS calls, to pull images and send logs.
- The container runs with a **read-only root filesystem**.

**Lab trade-off:** tasks run in the default VPC's public subnets with public IPs, so they can reach ECR without a NAT gateway, which costs about £25 a month. The security groups still block all direct inbound traffic. In production I'd use private subnets with a NAT gateway or VPC endpoints for ECR, S3 and CloudWatch, and put HTTPS on the listener with an ACM certificate.

### Deploy and test

```bash
cd infra/service
echo 'allowed_cidr = "'$(curl -s https://checkip.amazonaws.com)'/32"' > terraform.tfvars
terraform init -backend-config=backend.hcl
terraform plan
terraform apply

# Wait for 2 healthy targets
aws elbv2 describe-target-health --target-group-arn $(terraform output -raw target_group_arn) \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output table

# The "host" field alternates between the 2 tasks
URL=$(terraform output -raw url)
for i in 1 2 3 4 5 6; do curl -s $URL/; echo; done

aws logs tail /ecs/cloudops-containers --since 10m

terraform destroy   # the ALB costs money every hour, so destroy after testing
```

**Cost:** about 5p an hour while running (the ALB plus 2 small ARM tasks).

### Expected failure behaviour

| Failure | What ECS and the ALB should do | Load balancer error if it goes wrong |
|---|---|---|
| A task stops | ECS starts a replacement to get back to 2. The ALB sends traffic to the healthy task meanwhile | none |
| A bad image tag is deployed | New tasks fail with `CannotPullContainerError`, old tasks keep serving, and the circuit breaker rolls back | none |
| Security group blocks ALB to task traffic | Health checks time out (`Target.Timeout`) | **504** Gateway Timeout |
| No healthy tasks | Nothing to route to | **503** Service Unavailable |
| App returns an invalid response | | **502** Bad Gateway |

## CI/CD (GitHub Actions)

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every pull request and every push to `master`.

```
pull request:  test ──▶ build ARM64 image ──▶ Trivy scan ──▶ stop
push to master: test ──▶ build ARM64 image ──▶ Trivy scan ──▶ assume AWS role (OIDC) ──▶ push to ECR as <short SHA>
```

| Choice | Why |
|---|---|
| Tests run first (`needs: test`) | Nothing gets built if the tests fail |
| Native ARM runner (`ubuntu-24.04-arm`) | Builds ARM64 natively, which is much faster than emulating ARM on x86 |
| `provenance: false`, `sbom: false` | Pushes a single image manifest that ECR can scan (see troubleshooting #5) |
| Trivy scans **before** pushing | A vulnerable image never reaches the registry |
| Fails on HIGH or CRITICAL, `ignore-unfixed: true` | Blocks on vulnerabilities that can actually be fixed. Ones with no fix are tracked, not blocking |
| OIDC instead of access keys | No long-lived AWS credentials stored anywhere. GitHub exchanges a short-lived token for temporary credentials |
| AWS steps run only on push to `master` | Pull requests can't get AWS access, which matches the role's trust policy |
| Tag = short commit SHA | Every image traces back to an exact commit, and immutable tags keep that link fixed |
| Workflow token defaults to `contents: read` | Only the build job gets `id-token: write`, and only because it needs an OIDC token |
| **Every action pinned to a commit SHA** | Tags can be moved. In March 2026, attackers force-pushed most `aquasecurity/trivy-action` version tags to credential-stealing code. A commit SHA can't be changed |
| Dependabot for actions, pip and Docker | Keeps the pinned SHAs, Python packages and base image up to date, so pins don't go stale |

### AWS role for GitHub ([`infra/github_oidc.tf`](infra/github_oidc.tf))

- Trusts only GitHub's OIDC provider, only with the `sts.amazonaws.com` audience, and only for **this repository's `master` branch**, matched by its immutable owner and repo IDs.
- Can push to **this one ECR repository** and nothing else. `ecr:GetAuthorizationToken` has to use `*` because AWS doesn't support scoping it.

## Kubernetes (local, with kind)

The same image runs on Kubernetes using the manifests in [`k8s/`](k8s/), tested on a local [kind](https://kind.sigs.k8s.io/) cluster. kind uses the same Kubernetes API as EKS, at no cost.

| Manifest | What it does |
|---|---|
| `namespace.yaml` | Isolates the app in its own `cloudops` namespace |
| `deployment.yaml` | 3 replicas, rolling updates, probes, resource requests and a locked-down security context |
| `service.yaml` | A stable in-cluster address (`cloudops-containers:80`) that load-balances across ready pods |

| Setting | Why |
|---|---|
| `maxSurge: 1`, `maxUnavailable: 0` | An update adds a new pod before removing an old one, so capacity never drops below 3 |
| Readiness probe on `/health` | Controls whether a pod **gets traffic**. A failing pod is removed from the Service but kept running |
| Liveness probe on `/health` | Controls whether a pod **gets restarted**. Kubernetes ignores the Dockerfile `HEALTHCHECK` |
| Requests `50m` CPU and `64Mi` memory, limit `128Mi` memory | The scheduler reserves capacity, and a memory leak gets the container killed instead of the node starved. There's no CPU limit, which avoids throttling |
| `runAsNonRoot`, `allowPrivilegeEscalation: false`, `capabilities: drop ALL`, `readOnlyRootFilesystem`, `seccompProfile: RuntimeDefault` | The Kubernetes version of the image hardening: no root, no extra Linux privileges, no writes to the container filesystem, and syscall filtering |
| Versioned tags with `imagePullPolicy: IfNotPresent` | `:latest` would force a pull from a remote registry, which fails for locally loaded images |

### Run it

```bash
kind create cluster --name cloudops
docker buildx build --platform linux/arm64 --provenance=false --sbom=false -t cloudops-containers:k8s-1 --load .
kind load docker-image cloudops-containers:k8s-1 --name cloudops

kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/
kubectl get pods,endpoints -n cloudops

# Call the Service from inside the cluster. The "host" field (the pod name) changes between requests
kubectl run curl -n cloudops --rm -it --image=curlimages/curl --restart=Never -- \
  sh -c 'for i in 1 2 3 4 5 6; do curl -s cloudops-containers/; echo; done'

# Rolling update: change the image tag in deployment.yaml, then
kubectl apply -f k8s/deployment.yaml
kubectl rollout status deploy/cloudops-containers -n cloudops
kubectl rollout history deploy/cloudops-containers -n cloudops

kind delete cluster --name cloudops
```

`kubectl port-forward` connects to a single pod, so it's for debugging. It doesn't load-balance.

### Failure tests (run live)

| Test | What I did | What happened |
|---|---|---|
| Pod deleted | `kubectl delete pod` on one replica | The ReplicaSet created a replacement straight away to get back to 3. Same idea as ECS replacing a stopped task |
| Bad image tag | `kubectl set image ... app=cloudops-containers:9.9.9` | The new pod went to `ErrImagePull` and then `ImagePullBackOff`. **All 3 old pods kept serving**, because `maxUnavailable: 0`. Unlike ECS's circuit breaker, Kubernetes **did not roll back by itself**. The rollout stalled until I ran `kubectl rollout undo` |
| Broken readiness probe | Changed the readiness path to `/healthz` | The new pod was `Running` but `0/1` READY, with events showing `Readiness probe failed: ... statuscode: 404`. It was left out of the Service endpoints, so the old pods carried all the traffic. The liveness probe still passed, so it was never restarted. I fixed it by reverting the manifest and re-applying |

**Lessons:**
- **Readiness and liveness are different.** A broken readiness probe stalls a rollout safely. A broken liveness probe restarts healthy containers in a loop.
- **`kubectl rollout undo` is the emergency button.** It leaves the YAML in git out of step with the cluster, the same kind of drift as in Terraform. The durable fix is to revert the manifest and re-apply it, so git stays the source of truth (the GitOps approach).
- **Most kubectl mistakes are a missing namespace or resource.** Commands need *what* (`deploy/name`) and *where* (`-n cloudops`).

| ECS | Kubernetes |
|---|---|
| Task definition | Pod template in a Deployment |
| Task | Pod |
| Service (desired count) | Deployment (replicas) |
| ALB with target group health check | Service, with readiness probe |
| Circuit breaker with automatic rollback | Stalled rollout plus manual `rollout undo` (or a GitOps or progressive delivery tool) |

## Security choices

- **OS security updates.** The Dockerfile runs `apt-get upgrade` and then removes the package lists, so each build includes patched base packages without growing the image.
- **Non-root user.** The app runs as `appuser` (UID 10001), so a compromised process doesn't have root inside the container.
- **Slim base image.** `python:3.12-slim` ships fewer packages, so there's less to patch and a smaller attack surface.
- **Health check.** Docker checks `/health` every 30 seconds, so it reports whether the app actually responds, not just whether the process is alive. ECS and Kubernetes use the same idea.
- **`.dockerignore`.** It keeps git history, virtual environments, tests and local files out of the image.
- **Pinned dependencies with no pip cache.** Builds are repeatable, and the image carries no download cache.
- **Layer caching.** Dependencies are installed before the code is copied in, so a code change doesn't reinstall them.

## Troubleshooting

Numbers 1 to 4 are faults I caused on purpose to practise diagnosing them. Numbers 5 to 9 are real problems I hit while building and deploying.

### 1. Wrong port mapping

- **Symptom:** `curl localhost:8000/health` fails with *connection refused*, but `docker ps` shows the container running.
- **Cause:** I ran it with `-p 8000:9000`, which forwards host port 8000 to container port 9000. The app listens on 8000, so nothing answers on 9000.
- **Fix:** Map host port 8000 to the port the app actually listens on: `-p 8000:8000`. To check, `docker ps` shows the mapping, and `EXPOSE` or the app's start command shows the real port.

### 2. App listening only inside the container

- **Symptom:** `curl` from the host fails, but the same request run inside the container with `docker exec` works.
- **Cause:** I started uvicorn with `--host 127.0.0.1`. That makes it listen only on the container's own loopback interface, so traffic forwarded in from outside never reaches it.
- **Fix:** Start the app with `--host 0.0.0.0`, so it listens on all interfaces. On ECS or behind a load balancer, this same mistake makes health checks fail and tasks restart over and over.

### 3. Unhealthy container

- **Symptom:** `docker ps` shows the container as `Up` but `(unhealthy)`.
- **Cause:** I overrode the start command with `sleep 600`. The container is running, but no web server is up, so the `/health` check fails.
- **Fix:** Find out why the check fails with `docker inspect cc --format '{{json .State.Health}}'`, which shows each check's output. Then restore the correct start command. Lesson: a running process doesn't mean a working service.

### 4. Pushing over an existing tag

- **Symptom:** `docker push` fails with an error that the tag already exists and can't be overwritten.
- **Cause:** The ECR repository uses immutable tags. I rebuilt the image and tried to push it as `0.1.0` again.
- **Fix:** Push the new build under a new version tag, such as `0.1.1`. The rejection is working as intended: it stops a running service from silently changing underneath you.

### 5. Image not scanned in ECR (found during the real deployment)

- **Symptom:** Scan-on-push didn't produce results for `0.1.0`, and ECR showed its media type as `application/vnd.oci.image.index.v1+json`.
- **Cause:** By default, Docker Buildx attaches a provenance attestation, a record of how the image was built. That wraps the image in an OCI image index. ECR basic scanning only supports single image manifests, not indexes.
- **Fix:** Rebuilt with `--platform linux/arm64 --provenance=false --sbom=false` and pushed it as `0.1.1`. I confirmed the media type changed to `application/vnd.oci.image.manifest.v1+json` with `docker buildx imagetools inspect` and `aws ecr describe-images`, then scanned the new tag successfully.

### 6. Terraform deployed to the wrong region

- **Symptom:** `terraform plan` in `infra/service` failed with `reading ECR Repository (cloudops-containers): couldn't find resource`, even though the repository existed.
- **Cause:** The new stack had no `versions.tf`, so there was no `provider "aws"` block with a region. Terraform quietly fell back to my AWS CLI default (`eu-west-1`) and looked for the repository in Ireland, but it's in London (`eu-west-2`). The same missing file also meant there was no S3 backend, so state was being kept locally.
- **Fix:** Added `versions.tf` with `region = var.region` and `backend "s3" {}`, then ran `terraform init -backend-config=backend.hcl -migrate-state`. Lessons: every Terraform folder is a separate stack that inherits nothing from its parent, and the region should always be set in code, never taken from whoever's machine runs it. The provider region (where resources go) and the backend region (where state is stored) are separate settings.

### 7. Load balancer needs two Availability Zones

- **Symptom:** `terraform apply` failed creating the ALB: `ValidationError: At least two subnets in two different Availability Zones must be specified`.
- **Cause:** The subnet lookup (`aws_subnets` filtered on `default-for-az = true`) found fewer than two subnets, because default subnets had been removed from this account's default VPC. An ALB must span at least two AZs, so that it survives an AZ failure.
- **Fix:** Checked what the lookup returned with `terraform console` and listed the VPC's subnets with `aws ec2 describe-subnets`. Then I recreated the missing default subnets with `aws ec2 create-default-subnet --availability-zone <az>` in two AZs and re-ran `terraform apply`. Terraform carried on from where it stopped, because the resources created so far were already in state.

### 8. CI blocked a vulnerable dependency

- **Symptom:** The Trivy step failed the pipeline with a HIGH finding: CVE-2026-54283 in `starlette`, where request-form limits could be silently ignored, allowing denial of service.
- **Cause:** Starlette is the framework FastAPI is built on, so it's a transitive dependency. The pinned `fastapi==0.115.6` held it at a vulnerable version. ECR basic scanning hadn't flagged it, because it only checks OS packages, not Python libraries.
- **Fix:** Upgraded FastAPI to `0.165.0`, which requires a patched Starlette (`>=1.6.0`). Tests passed and the re-run scan was clean. Lessons: scan application dependencies as well as the OS, and keep Dependabot running so pinned versions don't go stale.

### 9. GitHub Actions couldn't assume the AWS role

- **Symptom:** On `master`, the *Configure AWS credentials (OIDC)* step failed 12 retries with `Not authorized to perform sts:AssumeRoleWithWebIdentity`. The role existed and the secret was correct.
- **Cause:** The role's trust policy used `StringEquals` on the subject claim `repo:Bigbat3744/cloudops-containers:ref:refs/heads/master`. I checked CloudTrail's `AssumeRoleWithWebIdentity` events to see what GitHub actually sent: `repo:Bigbat3744@<owner-id>/cloudops-containers@<repo-id>:ref:refs/heads/master`. The token includes immutable numeric owner and repo IDs, so the exact match failed.
- **Fix:** Updated the `sub` condition to the ID-based format and applied it, then confirmed the trust policy in AWS with `aws iam get-role`. The next run assumed the role and pushed to ECR. The ID-based claim is also more secure: a deleted repo recreated under the same name by someone else can't match it. Lesson: when AWS says "not authorized", use CloudTrail to see what was actually presented, and compare that with the policy instead of guessing.

## What's next

- [x] Push the image to Amazon ECR with Terraform (scan on push)
- [x] Deploy to ECS Fargate (ARM64), with 2 tasks behind an Application Load Balancer and logs in CloudWatch
- [ ] Run the failure tests live: stop a task, deploy a bad tag, block the security group
- [x] GitHub Actions: run tests, build, scan the image with Trivy, and push to ECR using OIDC
- [x] Run on Kubernetes locally with kind: Deployment, Service, probes, rolling update and failure tests
- [ ] Run Kubernetes on AWS (EKS) with the AWS Load Balancer Controller
