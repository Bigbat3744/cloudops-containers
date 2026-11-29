# cloudops-containers

A small Python (FastAPI) service, containerised with Docker. It is the base image for deploying to **Amazon ECS Fargate** and **Kubernetes** later in this project.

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
| CVE-2026-124851 | `libzstd` 1.5.7+dfsg-1 | Undefined (published 24 Nov 2026, not yet scored) | Information disclosure: crafted compressed data can leak an internal buffer through decompressed output | **Fixed.** Debian released a patched package (`1.5.7+dfsg-1+deb13u1`, DSA-6657-1). I rebuilt the image as `0.1.2` to pick it up and confirmed the new version with `dpkg -s libzstd1` |
| CVE-2026-91094 | `dpkg` 1.22.22 | Medium | Directory traversal when unpacking Debian 3.0 (quilt) *source* packages | **Accepted risk.** Debian marks it as a minor issue for trixie, with no security update planned. The container never unpacks source packages, so the vulnerable code path isn't reachable. I'll recheck on each rebuild |

How I triage scan findings:
1. Is the package in the OS or in the app's dependencies?
2. Is there a fixed version for this OS release? If so, rebuild or patch.
3. If not, is the vulnerable code path reachable in this container? Document the decision either way.

## Security choices

- **Non-root user.** The app runs as `appuser` (UID 10001), so a compromised process doesn't have root inside the container.
- **Slim base image.** `python:3.12-slim` ships fewer packages, so there's less to patch and a smaller attack surface.
- **Health check.** Docker checks `/health` every 30 seconds, so it reports whether the app actually responds, not just whether the process is alive. ECS and Kubernetes use the same idea.
- **`.dockerignore`.** It keeps git history, virtual environments, tests and local files out of the image.
- **Pinned dependencies with no pip cache.** Builds are repeatable, and the image carries no download cache.
- **Layer caching.** Dependencies are installed before the code is copied in, so a code change doesn't reinstall them.

## Troubleshooting

I broke the container on purpose in three ways to practise diagnosing common faults.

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

## What's next

- [x] Push the image to Amazon ECR with Terraform (scan on push)
- [ ] Deploy to ECS Fargate (ARM64), with 2 tasks behind an Application Load Balancer and logs in CloudWatch
- [ ] GitHub Actions: run tests, build, scan the image with Trivy, and push to ECR using OIDC
- [ ] Run on Kubernetes locally with kind: Deployment, Service, probes and a rolling update
