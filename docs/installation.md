# VibOps — Installation Guide

Complete step-by-step guide from zero to a running VibOps instance with a connected
GPU cluster and a working agent conversation.

---

## Table of Contents

1. [Server requirements](#1-server-requirements)
2. [Prerequisites](#2-prerequisites)
3. [Get a licence](#3-get-a-licence)
4. [Choose your deployment mode](#4-choose-your-deployment-mode)
   - [Option A — One-line install (`install.sh`)](#option-a--one-line-install-installsh)
   - [Option B — Docker Compose (POC / pilot)](#option-b--docker-compose-poc--pilot)
   - [Option C — Helm (production)](#option-c--helm-production)
5. [First login & onboarding wizard](#5-first-login--onboarding-wizard)
6. [Connect your first GPU cluster](#6-connect-your-first-gpu-cluster)
7. [First conversation with the agent](#7-first-conversation-with-the-agent)
8. [Invite your team](#8-invite-your-team)
9. [Configuration reference](#9-configuration-reference)
10. [On-prem LLM (air-gapped / sovereign)](#10-on-prem-llm-air-gapped--sovereign)
11. [Billing model](#11-billing-model)
12. [LLM Inference Proxy](#12-llm-inference-proxy)
13. [Upgrading](#13-upgrading)
14. [Troubleshooting](#14-troubleshooting)
15. [Uninstalling](#15-uninstalling)

---

## 1. Server requirements

VibOps runs on a Linux server — not on a workstation. The server must be reachable from the internet so that GPU cluster gateways can connect to it.

### POC / pilot (Docker Compose, up to ~20 users)

| Resource | Minimum | Recommended |
|----------|---------|-------------|
| CPU | 4 vCPU | 8 vCPU |
| RAM | 8 GB | 16 GB |
| Disk | 50 GB SSD | 100 GB SSD |
| OS | Ubuntu 22.04 LTS | Ubuntu 22.04 LTS |
| Network | Public IP, port 443 open | + domain name with TLS |

**RAM breakdown:** core 512 MB · worker 512 MB · agent 512 MB · console 256 MB · PostgreSQL 1 GB · Redis 256 MB · Prometheus + Grafana 512 MB · OS headroom 2 GB = ~6 GB total. 8 GB minimum, 16 GB comfortable.


### Pilot (Helm, on an existing cluster)

What the chart actually needs. PostgreSQL and Redis are bundled, so nothing is
provisioned beside them.

| Resource | Requirement |
|----------|-------------|
| Kubernetes | 1.27+, `linux/amd64` |
| Schedulable capacity | **2 vCPU and 2 GiB free**, on one node or several |
| StorageClass | one marked `(default)`, whatever its name — the chart claims 31 Gi across three volumes |
| PostgreSQL | bundled |
| Redis | bundled |

The chart requests **1200m of CPU and 1280 Mi** in total. Add the node's own
system pods and 2 vCPU / 2 GiB of *free* capacity is the floor — the figure to
check is what `kubectl describe node` reports as unallocated, not the instance
size.

Measured on 01/10/2026, on two providers:

- **Scaleway Kapsule**, two nodes, bundled datastores, `sbs-default`: seven pods
  Ready in 65 seconds.
- **OVH Managed Kubernetes**, one `d2-4` node (1.84 vCPU / 1.93 GiB
  allocatable), default class `csi-cinder-high-speed-gen2`: the three volumes
  bound, migrations ran, core answered healthy — and the console stayed
  `Pending` on `Insufficient cpu, Insufficient memory`. Six of seven pods fit.
  That node is below the floor, and it is what established the floor.

The second run is also what proves the storage fix travels: a default class
named nothing like `standard` binds all three volumes without configuration.

The row below was the only Helm sizing this guide offered until then, and it is
a production recommendation, not a floor. Quoted as a prerequisite it asks a
prospect for roughly three times what a pilot uses, which is how an evaluation
gets postponed.

### Production (Helm, multi-tenant, multiple clients)

Recommended once the installation carries real tenants and real traffic.

| Resource | Recommendation |
|----------|----------------|
| Kubernetes | 3 nodes, 4 vCPU / 16 GB each |
| PostgreSQL | Managed service (RDS, CloudSQL, AlloyDB) — 2 vCPU / 8 GB |
| Redis | Managed service (ElastiCache, Memorystore) |
| Storage | 200 GB+ for PostgreSQL data + backups |

### What VibOps does NOT need

- **No GPU** on the VibOps server itself — GPUs stay on the client GPU clusters, managed via gateways
- **No local LLM** if using `LLM_PROVIDER=claude` or `openai` — the model is called via external API

### What an installation reaches on the network

An installation is not self-contained: it pulls images and, in one mode, a
script and a compose file. Everything it reaches is listed here, so a firewall
rule can be written once rather than discovered during a maintenance window.

| Destination | Why | Which mode |
|---|---|---|
| `ghcr.io` | the seven VibOps images | all |
| `docker.io` (Docker Hub) | PostgreSQL, Redis, Caddy, Grafana, Prometheus, the Docker socket proxy | all |
| `vibops.ai` | `install.sh` and `docker-compose.yml` | one-line install only |
| `download.docker.com` | installs Docker when absent, from Docker's signed apt repository | one-line install only |
| your object storage or backup host | the off-host copy of the database backup, if you turn it on | all, optional |

Two of those are avoidable and one is not:

- **The Helm and Compose modes never touch `vibops.ai` or Docker's repository.**
  Clone the install repository (or take the release tarball), install Docker or
  Kubernetes with your own means, and the only destinations left are the two
  registries.
- **Nothing downloaded is executed as code**, with one exception you choose:
  `install.sh` itself, which you can download, verify against the published
  `SHA256SUMS`, and read before running. Docker
  arrives as signed packages from Docker's apt repository — the procedure their
  documentation gives for production — not as the `get.docker.com` convenience
  script, which Docker states is not for production use. Until v0.46.6 this
  script used that one; it configures Let's Encrypt and calls itself the
  production path, so it had no business doing so.
- **The registries are not avoidable in the general case.** Software has to come
  from somewhere. What an air-gapped site does instead is mirror them — see
  below.

**Nothing phones home.** Licence keys are RS256 JWTs verified with a public key
embedded in the product: no activation call, no licence server, no telemetry, no
version check. A VibOps that has pulled its images runs with no outbound
connection at all, except the two the operator configures:

- the **LLM provider**, when it is a hosted one (`api.anthropic.com`,
  `api.openai.com`…). Point `LLM_BASE_URL` at an on-premise endpoint and even
  that disappears.
- the **gateways**, which poll your VibOps server outbound over 443 — see the
  next section. They reach your server, not ours.

Optional integrations add their own destinations when enabled, and only then:
GitHub or GitLab webhooks, an SMTP server, a Slack or Teams webhook, an OIDC or
LDAP provider, an OTLP collector.

#### Verifying the images

Every VibOps image is signed at its digest by the release workflow, with no
private key involved: cosign obtains a short-lived certificate from Sigstore's
CA by presenting the workflow's OIDC token, signs, and records the signature in
the public Rekor transparency log. The signature therefore asserts *which
workflow, in which repository, at which tag* produced that digest — a claim a
stolen key could not make.

```bash
cosign verify \
  --certificate-identity-regexp '^https://github\.com/davidmacamara-boop/vibops/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/davidmacamara-boop/vibops-core:v0.80.1
```

The identity flags are not optional decoration. Without them you would be
checking that *someone* signed the image; with them you are checking that *we*
did, from our repository. Each image also carries a provenance attestation and
an SBOM — `cosign download sbom <image>` and
`cosign verify-attestation --type slsaprovenance <image>`.

**Our own images are pinned too, in what we distribute.** The Compose file
served at vibops.ai and the chart shipped in `vibops-install` carry digests,
resolved from the registry once the images exist; the repository itself keeps
tags so a local build still runs. A pinned Compose file belongs to one release:
`install.sh --version vX.Y.Z` therefore takes that release's own file from the
install repository, rather than swapping a tag under a digest that would ignore
it.

**Enforcing the signature, rather than hoping someone checks it.** A
verification an operator has to remember is a verification that does not happen,
and Kubernetes checks nothing by itself. `helm/vibops/policies/kyverno-verify-images.yaml`
is a Kyverno policy that refuses any `vibops-*` image without a signature issued
to our release workflow, and rewrites the reference to the verified digest so
the pod runs what was checked. It is not installed by the chart — Kyverno is a
cluster-wide decision.

It ships in `Enforce`: an unsigned `vibops-*` image is refused, not merely
reported. It spent its first days in `Audit` for the usual reason — a policy
that refuses before anyone has seen what it would refuse gets deleted during an
incident — and the audit was run on 22/09/2026 against the published images by
digest: `core`, `agent`, `console`, `connect`, `worker` and `llm-proxy` are all
signed at `v0.46.6`. Those are every image the chart deploys that the rule
matches; `postgres` and `redis` come from Docker Hub and are outside it.

Two things to know before applying it. If you build your own VibOps images,
sign them with the same identity or narrow `imageReferences` — the policy does
not care who built an image, only who signed it. And `failurePolicy: Fail`
means a cluster that cannot reach ghcr or Rekor refuses new pods rather than
admitting unverified ones; that is the intended trade, but it is a real
dependency on two external services, and an air-gapped cluster needs a mirrored
Rekor or this policy removed.

```bash
kubectl apply -f helm/vibops/policies/kyverno-verify-images.yaml
```

**Third-party images are pinned by digest** in both the Compose file and the
chart (`postgres`, `redis`, `caddy`, `grafana`, `prometheus`, the Docker socket
proxy). A tag is a moving pointer — its publisher can repoint it at different
content tomorrow, and every install after that pulls something nobody reviewed.
The digest is the content. Refreshing one is a commit that shows what changed.

#### Air-gapped installation

Mirror both registries into one of your own, then point the deployment at it.

```bash
# On a machine with network access — copies manifests by digest, no rebuild
for image in \
  ghcr.io/davidmacamara-boop/vibops-core:v0.80.1 \
  ghcr.io/davidmacamara-boop/vibops-agent:v0.80.1 \
  ghcr.io/davidmacamara-boop/vibops-console:v0.80.1 \
  ghcr.io/davidmacamara-boop/vibops-worker:v0.80.1 \
  ghcr.io/davidmacamara-boop/vibops-llm-proxy:v0.80.1 \
  ghcr.io/davidmacamara-boop/vibops-connect:v0.80.1 \
  docker.io/library/postgres:16-alpine \
  docker.io/library/redis:7-alpine \
  docker.io/library/caddy:2-alpine \
  docker.io/grafana/grafana:11.6.0 \
  docker.io/prom/prometheus:v3.4.0 \
  docker.io/tecnativa/docker-socket-proxy:0.2 ; do
    docker buildx imagetools create --tag registry.internal/vibops/${image##*/} "$image"
done
```

Then, for Helm, override the repositories in your values file (`images.core.repository`,
`images.agent.repository`, `images.console.repository`, `postgresql.image.repository`,
`redis.image.repository`); for Compose, set the image lines to your registry.

**Or take the archive instead of the loop above.** `scripts/package-delivery.sh
<client> <version>`, run on a machine with network access, asks the two charts
which images they deploy, pulls each one for `linux/amd64`, and writes a folder
you copy to the site:

```
images/            one tarball per image            images.txt
load-images.sh     loads them, retags and pushes to $REGISTRY
helm/              vibops and vibops-connect, packaged
values.example.yaml  SHA256SUMS  README-delivery.md
```

On site: `shasum -a 256 -c SHA256SUMS`, then
`REGISTRY=registry.internal ./load-images.sh`, then `helm install` with your
values. The script refuses to finish if an image a chart references is not in the
archive — the check that matters, because a missing image on an air-gapped site
shows up as `ImagePullBackOff` on a cluster that cannot go and fetch it.

It pulls the published images rather than rebuilding them, for three reasons and
the first one settles it: the chart's own Kyverno policy refuses an unsigned
`vibops-*` image, a rebuild is not what CI tested, and the published images are
amd64 only — a rebuild on an arm64 machine produces tarballs the client's nodes
cannot execute. Until 02/10/2026 it did rebuild, under names neither the chart nor
its own README agreed with, and without `postgres`, `redis` or `vibops-connect`:
the archive could not install anywhere.

**One thing the archive gives up**: images pushed to your own registry get new
digests, so the chart's digest pins no longer apply. `SHA256SUMS` is what
establishes integrity instead — verify it before loading.

**Installed from an archive on 02/10/2026**, on a managed OVH cluster (amd64),
through a registry running inside that cluster and fed by nothing but the
archive. The packaged chart and the archive's own values file brought up all
seven pods, every image reference resolved through the internal registry, and
`login` / `refresh` answered 200.

Then, with a NetworkPolicy cutting every route out of the cluster —
`api.anthropic.com`, `ghcr.io` and `registry-1.docker.io` all unreachable from
the pods — all seven pods were deleted and came back Ready, the API answered, the
console reached core, and the licence resolved to its trial limits. Nothing in
the running product needs an outbound connection.

Two honest limits of that run. The node already had `postgres` and `redis` in its
image cache from an earlier install, and their content digests are identical to
the archive's, so containerd resolved both manifests from the internal registry
but reused the cached layers — the archive's copies of those two were not
transferred. And a node with a cold cache *and* no route to the internet cannot
be arranged on managed Kubernetes, where the nodes are not yours to configure.

> **On PostgreSQL.** Until v0.46.6 the chart pulled a Bitnami image that existed
> only under `bitnamilegacy` — a copy that works and receives no updates,
> security ones included. The chart now runs its own PostgreSQL on the official
> `postgres:16-alpine`, the same image the Compose deployment has always used:
> one image to follow instead of two, and the CVE scan sees it.

### Network requirement for gateway connectivity

GPU cluster gateways connect to VibOps using **outbound HTTPS polling** (no inbound ports required on the cluster side). The only firewall rule needed on the cluster side:

```
Allow outbound HTTPS (port 443) → your-vibops-server.com
```

---

## 2. Prerequisites

### All deployments

| Tool | Minimum version | Check |
|------|----------------|-------|
| Docker | 24 | `docker --version` |
| Python | 3.11 | `python3 --version` |
| curl | any | `curl --version` |

### Production only (Helm)

| Tool | Minimum version | Check |
|------|----------------|-------|
| Kubernetes | 1.27 | `kubectl version` |
| Helm | 3.12 | `helm version` |
| PostgreSQL | 14 | (managed DB recommended) |

### API keys

| Key | Required | Where to get it |
|-----|----------|----------------|
| LLM API key | Depends on provider — not needed for Ollama | Claude: [console.anthropic.com](https://console.anthropic.com/settings/keys) · OpenAI: [platform.openai.com](https://platform.openai.com/api-keys) · or your own provider |
| VibOps licence key | No (15-day trial auto-starts) | david@vibops.ai |

---

## 3. Get a licence

VibOps starts a **15-day trial** automatically, with trial limits: **10 GPU, 5
users, 5 clusters**. No key required — skip to step 3 to install and come back
here when ready to activate. The trial applies to every install, whatever
`APP_ENV` says: until 03/11/2026 a Compose install, which leaves `APP_ENV` at its
`development` default, ran an unlimited and unexpiring "Development" licence
while announcing a trial. That licence now needs `VIBOPS_DEV_LICENCE=1`, which
no shipped file sets. When the trial ends, the product stays readable and stops
acting: creating a gateway, a user, an invite or a job answers 402.

| Plan | GPU | Users | Clusters |
|---|---|---|---|
| trial (no key) | 10 | 5 | 5 |
| starter | 10 | 5 | 2 |
| pro | 50 | 20 | 10 |
| enterprise | unlimited | unlimited | unlimited |

**"Clusters" counts gateways, not clusters.** `check_clusters` is called on
gateway creation with the number of `Gateway` rows in the organisation
(`core/app/api/v1/gateways.py`), so one site is one unit however many clusters
its gateway reports. The column keeps the name the plan uses; this is what it
measures. GPU is the sum reported by every gateway of the organisation, checked
on each heartbeat — a fleet that crosses it keeps running and the ping answers
`gpu_limit_exceeded` rather than dropping the metrics.

These are `PLAN_LIMITS` in `core/app/licence.py`, and `tests/test_licence_limits_documented.py`
fails if this table and that dictionary disagree. Until 01/10/2026 this
paragraph read "Starter limits (32 GPU / 5 users / 2 clusters)": it named the
wrong plan, and two of its three numbers were wrong — 32 appears nowhere in the
product. A prospect sizing a pilot against it would have planned for three
times the GPUs the trial allows.

### Activate a paid licence

Three routes. **Prefer the first** — it is the only one that needs no restart.

**Console** (recommended) — **Admin (⚙) → Licence**, paste the key, save. It is
validated, applied **hot**, and written to the database so it survives the next
restart. The page then shows which licence is active, where it came from, and
when the trial started.

**Docker Compose** — in `.env`:
```bash
LICENCE_KEY=eyJ...
```

**Helm** — in `my-values.yaml`:
```yaml
core:
  secret:
    licenceKey: "eyJ..."
```

Precedence is **database → environment → trial**. The database wins
deliberately: an operator who activates a licence in the console acts *after*
deployment, and an environment variable winning would silently undo that at the
first restart.

> **`LICENCE_KEY`, and `VIBOPS_LICENCE_KEY` also works.** Until 01/10/2026 the
> guide, the chart and `onboard-client.sh` all set `VIBOPS_LICENCE_KEY` while
> the setting is named `licence_key` — so pydantic dropped it (`extra="ignore"`)
> and **a licence installed through Helm never reached the product**. The
> deployment stayed on trial limits, in silence. Both spellings are accepted
> now, and `tests/test_deployment_env_names.py` fails if a deployment file sets
> a variable nothing reads.

The licence is a self-contained RS256 JWT, verified offline against a public key
compiled into the product. No activation call, no licence server, no telemetry —
and therefore **no revocation**: a key is valid until its `exp`.

### What happens when it expires

Expiry is checked in exactly three places, all returning **402**:

- creating a gateway
- creating a user
- sending an organisation invite

Everything else keeps running — gateways ping, metrics are stored, energy is
measured, the console works. **You can no longer add; you can still see.** The
countdown banner in the header is the only warning, so plan the renewal rather
than waiting for a refusal.

The GPU ceiling is separate and checked on every heartbeat. Crossing it does not
stop anything being recorded: the ping answers `gpu_limit_exceeded`, the gateway
logs it at the site, and the Licence page shows the real count against the
limit. Only *actions* are refused — a GPU deployment past quota returns 429.

Nothing renews itself: there is no reminder, no job, no mail. Contact
david@vibops.ai before the end date.

---

## 4. Choose your deployment mode

> **Architecture: linux/amd64 only.** The published images carry no arm64
> variant — it was withdrawn on 13/09/2026 because nothing pulled it. On an ARM
> host (AWS Graviton, Ampere, Apple Silicon) the pull fails with
> `no match for platform in manifest`, which names the symptom and not the cause.
> Verified on 20/09/2026 against a real cluster.

### Option A — One-line install (`install.sh`)

Fastest path on a fresh Linux VM (Ubuntu 22.04+ / Debian 12+). Installs Docker if
needed, generates secrets, pulls the images and starts the stack.

```bash
curl -fsSL https://vibops.ai/install.sh | bash
```

**Verify it first** — it runs as root, and a piped script is read by nobody:

```bash
curl -fsSLO https://vibops.ai/install.sh
curl -fsSL  https://vibops.ai/SHA256SUMS | sha256sum --ignore-missing -c -
# install.sh: OK
bash install.sh
```

`SHA256SUMS` is published beside the script at each release and covers
`install.sh` and `docker-compose.yml`; `SHA256SUMS.version` names the release it
belongs to. A mismatch prints `install.sh: FAILED` and exits non-zero, so it can
gate the run:

```bash
curl -fsSL https://vibops.ai/SHA256SUMS | sha256sum --ignore-missing -c - && bash install.sh
```

It is the protection you would want from any vendor asking you to run a script
as root, and it costs us one line in a workflow.

For anything beyond the defaults, pass options to the file you downloaded:

```bash
bash install.sh --domain vibops.example.com --llm-key sk-ant-xxx
```

#### Options

| Option | Default | Purpose |
|---|---|---|
| `--domain` | *(none)* | Domain for the reverse proxy. **Enables automatic HTTPS** — see below |
| `--version` | latest release | Image tag to deploy, e.g. `v0.80.1` |
| `--llm-key` | *(none)* | LLM provider API key. Can also be set later in `.env` |
| `--llm-model` | `claude-sonnet-5` | Model name, interpreted by the active provider |
| `--llm-provider` | `claude` | `claude`, `openai`, `ollama` or `nemotron` |
| `--admin-email` | `admin@vibops.local` | Console administrator account |
| `--admin-org` | `My Organisation` | Name of the organisation that account belongs to |
| `--admin-password` | *(generated)* | Random and printed at the end if omitted |
| `--dir` | `/opt/vibops` | Installation directory |

Every option also reads its environment variable of the same name
(`VIBOPS_DOMAIN`, `LLM_API_KEY`…), which is what you want for unattended installs.

**One install per host.** The Compose file fixes its container names
(`vibops_core`, `vibops_caddy`…), so two VibOps installations cannot run side by
side on the same machine whatever `--dir` says — and Compose derives its project
name from the directory name, so a `--dir` ending in `vibops` lands on the same
project as an existing install and **recreates its containers** with the new
configuration. The script now refuses that case, names the directory the existing
install lives in, and stops before downloading anything. Re-running it in the
*same* directory is still the documented way to repair or complete an install.

Found on 02/10/2026 by doing it: `--dir /root/essai/vibops` adopted the stack in
`/opt/vibops`, recreated its Caddy, and stopped on `Bind for 127.0.0.1:8000
failed: port is already allocated`.

#### HTTPS

**With `--domain`**, Caddy obtains a Let's Encrypt certificate on first start and
redirects HTTP to HTTPS. Nothing else to configure. Two prerequisites:

- the DNS record for that domain points to this machine;
- ports 80 and 443 are reachable from the internet (Let's Encrypt validates over
  port 80).

**"Points to this machine" excludes a proxied record.** Behind Cloudflare's orange
cloud the name resolves to Cloudflare, which terminates TLS itself: the
certificate a browser sees is Cloudflare's, Caddy never gets a working challenge,
and `--domain` buys you nothing. Either set that record to DNS-only for the
install, or stay on `:80` and let the proxy do the TLS — which is a legitimate
choice, and the one `vibops.ai`'s own demo makes.

If you have no name to spare, a Hetzner server already has one: the default
reverse DNS, `static.<reversed-ip>.clients.your-server.de`, resolves forward to
the server and Let's Encrypt will certify it.

**"Reachable" includes your provider's firewall, not just the host's.** On the
machine this was verified on, `ufw` was inactive and the host's `INPUT` policy was
`ACCEPT`, Caddy was listening on 80 and 443 — and from the internet the port
simply timed out (`code=000` after 10 s), because a cloud firewall in front of the
server admitted only Cloudflare. ACME then hangs with nothing to read: the
challenge request never arrives. Check from somewhere else, not from the host:

```bash
curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 http://your-host/   # must not be 000
```

There is no way around it: HTTP-01 needs inbound 80, TLS-ALPN-01 needs inbound
443, and DNS-01 needs a DNS-provider plugin that the `caddy:2-alpine` image does
not carry.

**Measured on 02/10/2026** on an amd64 host, with the Caddyfile `install.sh`
generates for `--domain`:

```
served key authentication  challenge=http-01  (four Let's Encrypt validators)
authorization finalized    authz_status=valid
certificate obtained successfully   issuer=acme-v02.api.letsencrypt.org-directory

issuer=C=US, O=Let's Encrypt, CN=YE2
subject=CN=<the requested name>        notAfter=Dec 31 12:50:32 2026 GMT
HTTP → 308 to https://<the requested name>/
```

Recreating the container against the same `caddy_data` volume produced **no new
ACME order** and served the same certificate — which is what that volume is for,
and why removing it would eventually hit Let's Encrypt's five-identical-per-week
limit.

If you have no name to spare, note that the certificate above was issued for a
Hetzner server's default reverse DNS
(`static.<reversed-ip>.clients.your-server.de`), which resolves forward to the
server and needs no DNS change.

`tests/test_install_sh_serves_https_for_a_domain.py` keeps the configuration
honest between runs: it has Caddy itself adapt the generated Caddyfile and fails
unless a domain yields `listen: [":443"]` with a host-matching rule, unless `:80`
yields no 443, and unless the deployment publishes both ports and keeps `/data`.

#### What it creates, and what it does not

The script creates the administrator **account** — an organisation, a user and the
password hash — by calling the product's own provisioning, and prints the password
if you did not pass one. You can log in as soon as it finishes.

Until 01/10/2026 it did not. It wrote an `AUTH_PASSWORD_HASH` into `.env`, which is
what *enables* authentication but creates no account, and it computed that hash with
PBKDF2-SHA512 while the product verifies with scrypt. `POST /auth/login`
authenticates against the `users` table only. So the install finished on
"Installation complete", announced `Admin: admin@vibops.local`, served a login page —
and the `users` table was empty. Nobody could get in. Found by running it.

**If you omit `--llm-key`**, the agent will restart in a loop and keep doing so: the
script sets `APP_ENV=production`, and in production the agent refuses to start with
no key when the provider is `claude`. That is deliberate. Set the key in `.env` and
run `docker compose up -d agent` — `up -d`, not `restart`, see Step 3 below.

**Without `--domain`**, the install falls back to plain HTTP on port 80 and says so.
That is acceptable behind a TLS-terminating proxy such as Cloudflare, or on a private
network — but **passwords and session tokens travel unencrypted** otherwise. Let's
Encrypt cannot issue certificates for bare IP addresses, which is why a domain is
required.

To switch an existing install to HTTPS, replace `:80` with the domain on the first
line of `/opt/vibops/Caddyfile`, then `docker compose restart caddy`.

#### Ports

Only Caddy publishes ports — 80 and 443. Core, agent, console, Grafana and Prometheus
stay on the internal Docker network and are reached through the proxy. Nothing else
needs to be opened in your firewall.

---

### Option B — Docker Compose (dev / POC)

Recommended for: local development, demos, POC with a client.
Everything runs in Docker on a single machine. No Kubernetes required.

#### Step 1 — Clone

```bash
git clone https://github.com/VibOpsai/vibops-install.git
cd vibops-install
```

That is the whole step. **The images are public** — no registry login, no token,
nothing to request. `scripts/check-connect-artifacts-public.sh` in the product
repository verifies it by pulling anonymously.

This section used to say the images were on a private registry and to run
`make login VIBOPS_REGISTRY_TOKEN=<your-token>`, asking the reader to contact us
for a credential. There is no `login` target in the Makefile: the command
answered `make: *** No rule to make target 'login'` on the very first line a
prospect typed, after they had waited for a token they never needed. Removed on
01/10/2026 after running this path from a fresh clone.

#### Step 2 — Run quickstart

```bash
make quickstart
```

`make quickstart` does the following automatically:
- Copies `.env.example` → `.env`
- Generates `SECRET_KEY`, `JWT_SECRET_KEY`, `POSTGRES_PASSWORD`,
  `REDIS_PASSWORD` and `GRAFANA_PASSWORD`
- Starts the full stack with `docker compose up -d`
- Runs `make check` to verify all services are healthy

Until 01/10/2026 it generated every one of those **except `REDIS_PASSWORD`**,
which the compose file requires. `docker compose up` therefore refused to start
with five interpolation errors — the documented happy path failed on a fresh
clone, at the second command.

#### Step 3 — Set your LLM provider

Open `.env` and set your API key:

```bash
# Default: Claude (recommended)
LLM_PROVIDER=claude
LLM_API_KEY=sk-ant-...

# Or: OpenAI-compatible on-prem endpoint
LLM_PROVIDER=openai
LLM_BASE_URL=http://your-llm-endpoint:8000/v1

# Or: Ollama (local, no API key required)
LLM_PROVIDER=ollama
```

Then apply it: `docker compose up -d agent`

**`up -d`, not `restart`.** This said `docker compose restart agent` until
01/10/2026. `restart` stops and starts the *existing* container, which keeps the
environment it was created with — it does not re-read `.env`. Measured on a
validation host: after setting `LLM_PROVIDER=ollama` and running `restart`, the
container still reported `LLM_PROVIDER=claude` and the agent kept failing on
`LLM_API_KEY missing`; `up -d agent` picked the new value up and the agent came
up healthy. So the documented way to install your own API key did nothing, and
the symptom was indistinguishable from an invalid key.

> **Authentication is always on.** The first visit opens the setup page, which creates the
> first organisation and its admin; every visit after that is a login. Until 14/12/2026 this
> note said that an empty `AUTH_PASSWORD_HASH` opened the console without a login screen: that
> was true of the console's own guard and of the agent, and false of core — a browser without
> a session reached the agent anonymous, which core admits as an admin of every tenant. A
> token-less request is now refused by all three services unless `ALLOW_ANONYMOUS=1` on a
> development stack. See Step 5.

#### Step 4 — Verify

```bash
make check
# or: curl http://localhost:8000/api/v1/health
```

Open **http://localhost** in your browser — or **http://SERVER_IP** on a remote
server, or your domain once you have set one in `Caddyfile`.

**The console is not on a port of its own.** Caddy serves it on 80 and 443, and
that is the only way in: the compose file publishes nothing for core or console
except core's health port on the loopback. This section said to open port 8003
until 01/10/2026 — the port the console listens on *inside* its container, and
which nothing maps. It never answered.

Services started by the stack, and how each is reached:

| Service | Reached at | Description |
|---------|------------|-------------|
| `caddy` | **80 / 443** | The only published entry point — serves the console and relays the gateway routes |
| `console` | through Caddy, on `/` | Web UI — open this in your browser |
| `core` | `127.0.0.1:8000` | REST API + job engine (Swagger: `/docs`) — loopback only |
| `agent` | `127.0.0.1:8001` | LLM agent — loopback only |
| `llm-proxy` | `127.0.0.1:8004` | LLM inference proxy — per-agent GPU cost attribution; loopback only, it has no authentication of its own (see section 12) |
| `worker` | — | Celery worker (job execution) |
| `beat` | — | Celery Beat (scheduled tasks) |
| `postgres` | 5432 | Database (internal) |
| `redis` | 6379 | Job queue broker (internal) |
| `prometheus` | **9090** | Metrics scraping + alerting rules |
| `grafana` | **3000** | Dashboards — admin / `${GRAFANA_PASSWORD:-vibops}` |
| `backup` | — | Daily `pg_dump` → `/backups/` (30-day retention) |
| `backup-offsite` | — | Copies each night's archive off the machine. Not started by default — see "Copying the backup off the machine" below |

#### Step 5 — Bootstrap the first admin user

Open the console: with no organisation yet, it shows the setup page, which creates
the first organisation and its admin account in the database (`POST /api/v1/auth/setup`).
Log in with that account afterwards. Nothing in `.env` turns authentication on or off:
`AUTH_PASSWORD_HASH` is no longer read by any access decision (it survives for
`install.sh`, which still writes it, and for older runbooks).

Until 14/12/2026 this step asked for `make hash` and a paste into `AUTH_PASSWORD_HASH`,
then `docker compose up -d core`. Core never read that variable; the agent and the
console did, as their only switch — and `up -d core` recreated neither of them.

This example said `$2b$12$...` until 01/10/2026. That is a bcrypt hash, and the
product does not use bcrypt: `hash_password` is scrypt and returns a hex salt
and a hex digest joined by a colon. A reader comparing the two would conclude
the command had misbehaved, and might truncate at the colon.

Create the first org + admin user:

```bash
make pilot-create-client ORG="My Company" EMAIL=admin@example.com PASSWORD=yourpassword
```

The script is **idempotent** — safe to re-run (password is updated on re-run).
It prints the JWT token directly, ready to use for the first API calls.

Log in at **http://localhost** (or **http://SERVER_IP** on a remote server) with the
credentials shown — Caddy serves the console on 80, as the table above says.

This line sent to port 8003 until 04/11/2026, which nothing publishes: the first
paragraph of this section had been corrected on 01/10/2026 and this one, twenty
lines below it, had not.

> **Pilot clients** — to provision additional client orgs (each isolated), run `make pilot-create-client` once per client.

> **Password reset by email** — for the "Forgot password" flow to send emails, configure `SMTP_HOST`, `SMTP_USER`, `SMTP_PASSWORD`, and `SMTP_FROM` in `.env` before going live. Without SMTP, the reset token is returned directly in the API response (dev mode only — not suitable for production).

#### Backups

The `backup` service dumps the database every night into the `backups` volume
and keeps 30 days. Two files per night — the database and the cluster roles,
both needed to restore onto a fresh machine — and the service reports *healthy*
only once it has produced an archive it can open and find tables in:

```bash
docker compose ps backup                 # healthy = a recent, readable archive exists
make backup-list                         # what is on the volume
make backup-now                          # one off-schedule, right now
```

##### ⚠ The archives are encrypted, and the key is in `.env`

`make quickstart` and `install.sh` generate a `BACKUP_PASSPHRASE` for any new
install, and the archives are then written as `vibops_<date>.sql.gz.enc`.
**That key exists only in `.env`.** Lose the file and the thirty days of
archives — and every off-host copy of them — can no longer be opened, by you or
by us. Keep a copy of `.env` somewhere other than this machine, today:

```bash
grep BACKUP_PASSPHRASE .env
```

An existing deployment that upgrades has no such key, so nothing changes for it
until one is set — the archives stay in the clear and the restore procedure
stays the one it knows. To start encrypting, put a key in `.env` and restart the
service:

```bash
echo "BACKUP_PASSPHRASE=$(openssl rand -hex 32)" >> .env
docker compose up -d backup
```

The cleartext archives already on the volume are left alone and age out over
the next thirty days — at the moment you turn encryption on they are the only
backups you have. Both forms are expired by retention, and both are copied
off-host.

AES-256-CBC, PBKDF2 with 600 000 iterations, applied **in the same stream as
the dump**: nothing in the clear is ever written to the volume. That is why the
service runs the Debian `postgres:16` image rather than the alpine one the
database runs — it is the only image carrying both `pg_dump` and `openssl`. A
file that was unlinked is not a file that was erased, and a stolen disk is what
this protects against.

It gives confidentiality, not authenticity: `openssl enc` has no authenticated
mode, so an adversary who can rewrite the ciphertext is not detected. Corruption
is: an altered byte makes the decryption fail, and a wrong key says
`bad decrypt` rather than producing silent garbage.

#### Copying the backup off the machine

The volume above is on this machine. A disk, a VM or a region lost takes the
database and every backup of it together — so the copy below is the one that
matters for anything beyond a POC.

It is not started with the rest, because the destination is yours and no default
can invent it. Add to `.env`:

```bash
BACKUP_REMOTE_PATH=acme-vibops-backups/prod     # bucket and prefix, no leading slash
BACKUP_REMOTE_RETENTION_DAYS=90                 # optional, defaults to 30

RCLONE_CONFIG_OFFSITE_TYPE=s3
RCLONE_CONFIG_OFFSITE_PROVIDER=Other
RCLONE_CONFIG_OFFSITE_ENDPOINT=https://s3.gra.io.cloud.ovh.net
RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID=...
RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY=...
```

Then start it:

```bash
docker compose --profile offsite up -d
docker compose ps backup-offsite         # healthy = the destination holds a recent copy
docker compose logs backup-offsite
# offsite: acme-vibops-backups/prod <- vibops_2026-10-03.sql.gz globals_2026-10-03.sql.gz
```

The transport is [rclone](https://rclone.org/), so no provider is built in —
S3 on any cloud, SFTP to another machine, Azure Blob, Google Cloud Storage or
anything else rclone supports works with no change to the compose file. The
remote is always called `offsite`:

| Target | Keys beyond `TYPE` |
|--------|--------------------|
| AWS S3 | `PROVIDER=AWS`, `REGION`, `ACCESS_KEY_ID`, `SECRET_ACCESS_KEY` |
| OVH, Scaleway, any S3-compatible | `PROVIDER=Other`, `ENDPOINT`, `ACCESS_KEY_ID`, `SECRET_ACCESS_KEY` |
| Another machine over SSH | `TYPE=sftp`, `HOST`, `USER`, and `KEY_PEM` or `PASS` (obscured — `rclone obscure`) |
| Azure Blob | `TYPE=azureblob`, `ACCOUNT`, `KEY` |

Two details worth knowing:

- **It retries every hour, not every day.** The copy is only transferred when
  the destination does not already hold it, so a destination that was
  unreachable at 02:30 is caught up within the hour instead of the next day.
- **`healthy` means the destination holds a recent copy** — the check asks the
  destination, not a local marker. Revoked credentials, a renamed bucket or an
  unpaid invoice leave the container running and the loop logging its failure
  into a stream nobody reads; `docker compose ps` is where you see it.

To restore a local archive, work inside the `backup` container — it already
has the archive, the key, and the database connection:

```bash
docker compose exec backup bash

D=2026-10-03                              # the archive you picked
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE \
  -in /backups/globals_$D.sql.gz.enc -out /tmp/globals.sql.gz
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE \
  -in /backups/vibops_$D.sql.gz.enc  -out /tmp/vibops.sql.gz

# Roles first. One `role … already exists` error per role that is already
# there is expected — do not add ON_ERROR_STOP, it would skip vibops_app.
gzip -dc /tmp/globals.sql.gz | psql -d postgres

# Never over the live database.
psql -d postgres -c "CREATE DATABASE vibops_restore"
gzip -dc /tmp/vibops.sql.gz | psql -d vibops_restore 2>&1 | tee /tmp/restore.log
grep -c '^ERROR' /tmp/restore.log         # must be 0 — psql exits 0 regardless
```

Then compare `vibops_db` against `vibops_restore` before promoting anything —
row counts, and the row-level-security state, which is the part that fails
silently. `docs/runbooks/backup-restore.md` has that comparison and the rest of
the drill.

To restore from the off-host copy, fetch it back into the `backups` volume and
then restore as above. The `backup-offsite` service mounts that volume
read-only — it transports, it does not write — so the fetch is a one-off
container that mounts it writable:

```bash
docker volume ls | grep backups          # the project prefix depends on your directory
docker run --rm --env-file .env \
  -e RCLONE_CONFIG=/tmp/rclone.conf -e HOME=/tmp \
  -v <project>_backups:/backups \
  rclone/rclone:1.75.1 copy "offsite:$BACKUP_REMOTE_PATH" /backups \
    --include 'vibops_*.sql.gz' --include 'globals_*.sql.gz'
```

`docs/runbooks/backup-restore.md` has the full drill from there, including the
one error that is expected while restoring the roles.

---

### Option C — Helm (production)

Recommended for: CSP client deployments, enterprise on-prem, any production workload.

#### Step 1 — Fetch the chart

The charts ship **in the public install repository**, alongside the compose
file and this guide. There is no Helm *repository* to add — no chart index is
served — so take the charts from the source tree.

```bash
git clone https://github.com/VibOpsai/vibops-install.git
cd vibops-install        # contains helm/vibops and charts/vibops-connect
```

That is the whole step: `helm/vibops` declares **no chart dependencies**, so
there is no `helm dependency update` to run and no repository to add. PostgreSQL
and Redis are deployed from the official `postgres` and `redis` images, not from
subcharts.

This step opened with `helm repo add bitnami … # PostgreSQL/Redis dependencies`
until 01/10/2026. Those dependencies do not exist: the two commands added a
repository nothing reads, and the comment asserted a chart structure the chart
does not have. Removed after installing the chart on k3s.

In an air-gapped installation, the same two charts are inside the delivery
archive produced by `scripts/package-delivery.sh`; no clone and no outbound flow
are required. That archive also carries every image the two charts deploy, a
`load-images.sh` that pushes them to your registry under the names the charts
expect, a values file that only sets keys the charts declare, and `SHA256SUMS`.

Wherever the steps below reference a chart, use its path in that tree.

#### Step 2 — Prepare your values file

`helm install vibops ./helm/vibops -n vibops --create-namespace` needs no values
file at all: every credential is generated on install and kept across upgrades.
A values file is for what only you can provide — your LLM key, your ingress host,
your SMTP server (never commit it; store it in your secrets manager):

```yaml
# ── LLM provider ──────────────────────────────────────────────
agent:
  secret:
    llmApiKey: "sk-ant-..."            # REQUIRED (or configure on-prem LLM below)

# ── Security ──────────────────────────────────────────────────
# Nothing to fill in. The chart generates every secret core needs on first
# install — signing keys, the vault key, the internal API key, both webhook
# secrets, the database and broker passwords — and keeps them for the life of
# the release. Set one of them only to impose your own value.
core:
  secret:
    authPasswordHash: ""               # legacy — nothing reads it for access since 14/12/2026; keep empty

    # Licence — leave empty for 15-day trial
    licenceKey: ""

    # ── Email / SMTP (required for password reset in multi-user mode) ──
    smtpHost:     "smtp.yourprovider.com"   # e.g. smtp.sendgrid.net
    smtpPort:     "587"
    smtpUser:     "apikey"
    smtpPassword: "SG.xxx"
    smtpFrom:     "noreply@yourcompany.com"
    # The chart's NetworkPolicy opens `smtpPort` for core only when `smtpHost`
    # is set, so a relay on 465, 25 or 1025 works without editing the policy.
    #
    # Adding these to an existing release recreates the core, worker and beat
    # pods — a pod keeps the environment it was created with, so a Secret update
    # alone would change nothing. The chart carries a checksum annotation for
    # exactly this; `helm upgrade --wait` returns once the new pods are up.

# ── Database and broker ───────────────────────────────────────
# Bundled by default, with generated passwords. Nothing to supply.
#
# Managed instead (RDS, CloudSQL, AlloyDB, ElastiCache…): disable the bundled
# ones and give core the two URLs. They belong under core.secret, not core.env
# — core.env holds no connection string, and a URL placed there is read by
# nothing.
# postgresql:
#   enabled: false
# redis:
#   enabled: false
# core:
#   secret:
#     databaseUrl: "postgresql+asyncpg://vibops_app:pass@my-pg-host:5432/vibops"
#     redisUrl:    "redis://:pass@my-redis-host:6379/0"
#
# Use a role **without BYPASSRLS** in that URL. Tenant isolation is enforced by
# PostgreSQL row-level security (ADR 0047), and the policies do not apply to a
# role that bypasses them — which a database owner normally does. The chart
# creates `vibops_app` for exactly this and grants it what the product needs;
# point the URL at that role, not at the account that owns the database.
#
# Core states which it got, on every start:
#   Isolation : connecte en « vibops_app », RLS applicable.
#   Isolation : connecte en « vibops », qui contourne la Row Level Security…

# ── Ingress + TLS ─────────────────────────────────────────────
# Two prerequisites, neither installed by this chart — see below.
ingress:
  enabled: true
  className: nginx    # or alb, traefik…
  host: vibops.mycompany.com
  annotations:
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
  tls:
    - secretName: vibops-tls
      hosts: [vibops.mycompany.com]
```

**`ingress.enabled: true` needs two things the chart does not provide**, and it
fails silently without them:

1. **An ingress controller** whose class matches `className` — ingress-nginx,
   AWS ALB, Traefik. The chart creates an `Ingress` object; something has to act
   on it.
2. **cert-manager, and a `ClusterIssuer` actually named as in the annotation.**
   The annotation is a reference, not an instruction: with no cert-manager, no
   one reads it.

Also check the DNS record for `host` resolves to the controller's external
address, and that ports 80 and 443 reach it — an HTTP-01 challenge is validated
over port 80.

This block was documented with no mention of either prerequisite until
01/10/2026. Installed as written on a bare Scaleway Kapsule, it gives:

```
helm install …                       → exit 0, STATUS: deployed
kubectl get ingress -n vibops        → created, NO address assigned
kubectl get secret vibops-tls        → Error: secrets "vibops-tls" not found
kubectl get events (Ingress)         → No resources found
curl http://host/  curl https://host/ → 000 and 000
```

A green install that serves nothing, and not one message anywhere saying why.
With ingress-nginx and cert-manager installed and a `letsencrypt-prod` issuer,
the same values file produced a real Let's Encrypt certificate in under a
minute, HTTPS 200 with verification passing, and a 308 from HTTP to HTTPS.

#### Network policies

The chart installs NetworkPolicies and they are **enabled by default**
(`networkPolicy.enabled`). Whether they do anything depends on your CNI: Calico,
Cilium and Canal enforce them, plain flannel ignores them silently. Check before
you rely on them — and before you blame them:

```bash
kubectl get pods -n kube-system | grep -Ei 'calico|cilium|canal'
```

What they allow for core: its database, Redis, DNS, outbound HTTPS for
notification channels, your SMTP port when you set one, plus inbound from the
agent, the console, an ingress controller, and Connect gateways running anywhere
in the same cluster. A gateway reaching core from **another namespace of the same
cluster** is allowed by name (`app.kubernetes.io/name: vibops-connect`); a remote
gateway comes in through the Ingress and is not concerned.

Verified on 02/10/2026 on a managed OVH cluster running Canal, after confirming
with a disposable pod that the cluster really does drop what a policy denies.

**The first admin is created on the console's setup page**, on the first visit, in
the database. Until 14/12/2026 this section asked for a password hash pasted into
`authPasswordHash`: core never read it for access, and the chart passed it to
neither the agent nor the console — the two services that did read it, as their
only switch — so a Helm install ran both with a token-less request admitted as the
reserved organisation. Both now refuse such a request unless `ALLOW_ANONYMOUS=1`
on a development process, which the chart never sets.

#### Step 3 — Install

The chart claims three volumes — 20 Gi for PostgreSQL, 10 Gi for the agent's
training data, 1 Gi for the console — from your **default StorageClass**. Check
you have one before installing; the pods stay `Pending` without it, and nothing
else says why:

```bash
kubectl get storageclass          # one line must be marked (default)
```

```bash
helm install vibops ./helm/vibops \
  -n vibops --create-namespace \
  -f my-values.yaml \
  --wait --timeout 10m
```

Watch the rollout:

```bash
kubectl -n vibops get pods -w
# All pods should reach Running/Ready state
# The core pod runs Alembic migrations before starting — this is normal
```

#### Step 4 — Bootstrap the first admin user

```bash
kubectl exec -n vibops deploy/vibops-core -- \
  python -m scripts.bootstrap \
    --org      "My Company" \
    --slug     my-company \
    --username admin \
    --email    admin@mycompany.com \
    --password "yourpassword"
```

#### Step 5 — Verify

**If you configured `ingress` in your values file**, use your host:

```bash
curl https://vibops.mycompany.com/api/v1/health
# → {"status": "ok"}
```

**If you did not** — and Step 2 says a values file is optional, so this is the
default — the chart creates **no Ingress and no LoadBalancer**: every service is
`ClusterIP`. Nothing is reachable from outside the cluster, by design. Reach it
through the API server instead:

```bash
kubectl -n vibops port-forward svc/vibops-core 8000:8000 &
curl http://localhost:8000/api/v1/health
# → {"status":"ok","environment":"production", …}

kubectl -n vibops port-forward svc/vibops-console 8003:8003 &
# then open http://localhost:8003
```

This step gave only the ingress URL until 01/10/2026. A reader who had followed
Steps 1 to 4 exactly — a correct, working install — had no way to verify it and
no way to open the console: the only command offered pointed at a host no
resource served.

Open the console, then continue with section 5 below.

#### Backups

With the bundled database — `postgresql.enabled: true`, the default — the chart
deploys a nightly backup. There is nothing to set:

```bash
kubectl -n vibops get cronjob vibops-backup
# NAME             SCHEDULE     SUSPEND   ACTIVE   LAST SCHEDULE
# vibops-backup    30 2 * * *   False     0        <none>
```

At 02:30 UTC it writes two files to a volume of its own, `vibops-backups`:

| File | What it holds | Why both |
|------|---------------|----------|
| `vibops_YYYY-MM-DD.sql.gz.enc` | The database | |
| `globals_YYYY-MM-DD.sql.gz.enc` | Roles and grants | A restore onto a fresh cluster fails without it — the roles do not exist yet |

Thirty days are kept. The job verifies the archive contains a schema before
pruning anything, so a night that produced nothing usable cannot expire the last
good copy.

The install also leaves a completed one-shot job behind for a quarter of an hour:

```bash
kubectl -n vibops get job -l app.kubernetes.io/component=backup
# NAME                      STATUS     COMPLETIONS
# vibops-backup-volume-1    Complete   1/1
```

It mounts the backup volume, writes a file, reads it back and exits — and it
exists for two reasons. It proves the volume is writable by uid 999 at install
time, rather than at 02:30 in a job history nobody reads; and on a storage class
that binds in `WaitForFirstConsumer` (k3s, GKE's `standard-rwo`, gp3 via
ebs-csi), it is what gets the volume provisioned at all. Without a pod mounting
it, the claim stays `Pending` and `helm install --wait` fails after its timeout.
It deletes itself; the number in the name is the release revision, so each
upgrade re-runs the check.

##### ⚠ Export the backup key on the day you install

**The archives are encrypted, and the key exists only inside your cluster.**
`helm install` and every `helm upgrade` print the command; run it once and put
the output where you keep your other break-glass secrets:

```bash
kubectl -n vibops get secret vibops-backup-key \
  -o jsonpath='{.data.BACKUP_PASSPHRASE}' | base64 -d; echo
```

Deleting the namespace destroys the key, while the backup volume survives on
purpose and so does every off-host copy. That combination leaves thirty days of
archives and nothing to open them with — by you or by us. The key and the
volume both carry `helm.sh/resource-policy: keep` so that a `helm uninstall`
keeps the pair together, but a namespace deletion takes both.

To keep the key under your own management instead, create the Secret yourself
and point the chart at it:

```bash
kubectl -n vibops create secret generic my-backup-key \
  --from-literal=BACKUP_PASSPHRASE="$(openssl rand -base64 36)"
```

```yaml
postgresql:
  backup:
    encryption:
      existingSecret: my-backup-key
```

##### What the encryption does and does not do

AES-256-CBC, PBKDF2 with 600 000 iterations, applied **in the same stream as
the dump**. `pg_dump` writes into the cipher; nothing in the clear is ever
written to the backup volume.

That last point is the whole design. A file that was unlinked is not a file
that was erased — its blocks stay readable on the device until something
overwrites them, and a stolen disk is exactly what this protects against. So
the backup container runs `postgres:16` (Debian) rather than the `16-alpine`
the server runs: it is the only image carrying both `pg_dump` and `openssl`.
**An air-gapped site therefore mirrors two PostgreSQL images** — the alpine one
for the server, the Debian one for the backup. The server stays on alpine
deliberately: Debian is glibc, Alpine is musl, and changing libc under an
existing data directory can change collation ordering and leave indexes wrong.

| | |
|---|---|
| **Covered** | A stolen or decommissioned disk. A forgotten volume snapshot. An object-store bucket left readable. Anyone who obtains a copy of the files without the key. |
| **Not covered** | Someone who can read the running pod's environment — the key has to be reachable by the process that encrypts. And authenticity: an adversary able to rewrite the ciphertext is not detected, because `openssl enc` offers no authenticated mode. |
| **Also true** | Corruption *is* detected. A single altered byte makes the decryption fail on restore, and a wrong key says `bad decrypt` rather than producing silent garbage. |

The only cleartext anywhere is the cluster roles file — a few kilobytes of
`CREATE ROLE` and `GRANT`, whatever the size of the database — and it is staged
in a memory-backed volume, never on a disk.

`encryption.enabled: false` turns this off. The archives are then readable by
anyone who reaches the volume or, if the off-host copy is on, the bucket.

**This did not exist until 03/10/2026.** `postgresql.enabled: true` deployed a
database and nothing dumped it: no cron, no `pg_dump`, no volume. The enterprise
values file sets `postgresql.enabled: false` and delegates to a managed database
that backs itself up, so the gap only affected installs that used the bundled
one — which is every install that follows this option as written. Nothing failed
and no install reported anything; it would have surfaced on the day a restore
was needed.

Run one now rather than waiting for 02:30:

```bash
kubectl -n vibops create job --from=cronjob/vibops-backup backup-now
kubectl -n vibops wait --for=condition=complete job/backup-now --timeout=10m
kubectl -n vibops logs job/backup-now
# backup: -rw-rw-r-- 1 999 ping 614 Oct 3 16:07 /backups/vibops_2026-10-03.sql.gz
```

Measured on 03/10/2026 on a managed OVH cluster (Calico, policies enforced):
the job completes in 5 seconds, the 20 Gi claim binds on Cinder with no storage
class set, and the archive restores into a fresh database with every row back.

**To restore**, decrypt first, then feed `psql`. Two stages, because no single
image carries both OpenSSL and `psql`; any pod that talks to the database needs
`app.kubernetes.io/component: backup` among its labels or the network policy
will not admit it:

```bash
kubectl -n vibops exec vibops-db-0 -- psql -U vibops -d postgres \
  -c 'CREATE DATABASE restored'

# Stage 1 — in the core image, with BACKUP_PASSPHRASE from the Secret:
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 \
  -pass env:BACKUP_PASSPHRASE \
  -in /backups/vibops_<date>.sql.gz.enc -out /work/vibops.sql.gz

# Stage 2 — in the postgres image, sharing /work:
gzip -dc /work/globals.sql.gz | psql -d postgres    # one error is expected
gzip -dc /work/vibops.sql.gz  | psql -d restored
```

`docs/runbooks/backup-restore.md` carries the full drill.

One thing this leaves open, and one thing it deliberately does not do:

- **A dump on the cluster does not survive the cluster.** The volume sits on
  cloud storage in the database's own region. Human error and logical
  corruption are covered; losing the region loses the database and every backup
  of it together. The copy below is what closes that, and it is worth turning
  on.
- **With an external database — `postgresql.enabled: false` — the chart deploys
  no backup job at all**, and `kubectl get cronjob` returns nothing. That is
  correct: a managed database backs itself up on its provider's schedule, and a
  job of ours pointing at it would dump a server you did not ask us to touch.
  **Check that your provider's backups are actually on**, because nothing in
  this chart will tell you if they are not.

##### Copying the backup off the cluster

Off by default, because the destination is yours and no default can invent it.
Turning it on adds a second stage to the same nightly job: the dump runs first,
then the archive is copied out and read back.

The transport is [rclone](https://rclone.org/), configured entirely through its
own environment variables. The chart models no provider — S3 on any cloud, SFTP
to another machine, Azure Blob, Google Cloud Storage, Backblaze, anything rclone
supports works with no chart change. The remote is always called `offsite`:

```bash
kubectl -n vibops create secret generic vibops-offsite \
  --from-literal=RCLONE_CONFIG_OFFSITE_TYPE=s3 \
  --from-literal=RCLONE_CONFIG_OFFSITE_PROVIDER=Other \
  --from-literal=RCLONE_CONFIG_OFFSITE_ENDPOINT=https://s3.gra.io.cloud.ovh.net \
  --from-literal=RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID=... \
  --from-literal=RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY=...
```

Then, in your values file:

```yaml
postgresql:
  backup:
    remote:
      enabled: true
      path: "acme-vibops-backups/prod"   # bucket and prefix, no leading slash
      existingSecret: vibops-offsite
      retentionDays: 90                  # optional; defaults to the local 30
```

Create the Secret yourself rather than putting the credential in values: a
`--set` secret stays in `helm get values` and in the release history for as long
as the release does. The chart will also render a Secret from a
`remote.config` map if you prefer that for a pilot.

The keys for the common targets:

| Target | Keys beyond `TYPE` |
|--------|--------------------|
| AWS S3 | `PROVIDER=AWS`, `REGION`, `ACCESS_KEY_ID`, `SECRET_ACCESS_KEY` |
| OVH, Scaleway, any S3-compatible | `PROVIDER=Other`, `ENDPOINT`, `ACCESS_KEY_ID`, `SECRET_ACCESS_KEY` |
| Another machine over SSH | `TYPE=sftp`, `HOST`, `USER`, and `KEY_PEM` or `PASS` (obscured — `rclone obscure`) |
| Azure Blob | `TYPE=azureblob`, `ACCOUNT`, `KEY` |

**The chart refuses to render if `enabled: true` has no `path` or no
credentials.** That is deliberate: a transfer job that copies nowhere is worse
than no job, because it reports success every night.

What the job does, and why each step is there:

1. Checks today's two files exist and are not empty. `rclone copy /backups
   dest:` succeeds on an empty directory — that is the failure this whole
   mechanism exists to refuse, so the files are named rather than globbed.
2. Copies them.
3. **Reads the destination back** with `rclone check`. `copy` verifies its own
   transfer; `check` verifies what the destination holds now, which is the
   question actually being asked. A remote object replaced by the same number
   of different bytes is caught on `md5 differ`.
4. Expires remote copies older than `retentionDays`, filtered to the two
   filename patterns above, so a mistyped `path` can at worst delete nothing.

Any of those failing fails the job. Verified on 03/10/2026 against an
S3 endpoint outside the release's namespace: both objects land, `check` reports
`0 differences found, 2 matching files`, wrong credentials make the job `Failed`
rather than `Complete`, and an archive fetched back **from the destination**
restores into a fresh database with every row.

To restore from the off-host copy, fetch it with the same Secret and pipe it
into `psql` — two stages, because no single image carries both tools:

```bash
# Stage 1, in an rclone pod with envFrom the same Secret:
rclone copy offsite:acme-vibops-backups/prod /work \
  --include 'vibops_*.sql.gz' --include 'globals_*.sql.gz'
# Stage 2, in a postgres pod sharing that volume:
gzip -dc /work/globals_<date>.sql.gz | psql -d postgres   # one error is expected
gzip -dc /work/vibops_<date>.sql.gz  | psql -d restored
```

In an air-gapped installation the transfer image is already in the delivery
archive, whether or not you turn the copy on.

#### Optional: use the automated onboarding script

For CSP or enterprise deployments, the `onboard-client.sh` script handles steps 1–4
automatically, including secret generation, Helm install and rollout verification:

```bash
# Enterprise deployment
./scripts/onboard-client.sh \
  --segment      enterprise \
  --org          mycompany \
  --host         vibops.internal.mycompany.com \
  --db-url       "postgresql+asyncpg://vibops:pass@db.internal:5432/vibops_db" \
  --redis        "redis://redis.internal:6379/0" \
  --anthropic-key sk-ant-... \
  --licence-key  "eyJ..."

# CSP deployment (for a specific client)
./scripts/onboard-client.sh \
  --segment      csp \
  --org          acme-corp \
  --host         vibops.acme.com \
  --db-url       "postgresql+asyncpg://vibops:pass@db.acme.com:5432/vibops_db" \
  --redis        "redis://cache.acme.com:6379/0" \
  --anthropic-key sk-ant-... \
  --licence-key  "eyJ..."

# Dry-run to preview what will be executed
./scripts/onboard-client.sh --segment enterprise --org mycompany ... --dry-run
```

---

## 5. First login & onboarding wizard

Open the console URL in your browser.

**First-run setup**: if no admin account exists, the console shows a setup form. Enter your organization name, admin email, and password to bootstrap the instance.

**Returning users**: log in with your credentials.

### Onboarding wizard

On first login, if no infrastructure is connected yet, a 5-step onboarding wizard appears automatically.

**Step 1 — AI Provider**

Configure which LLM powers the VibOps agent:

- **Anthropic (Claude)** — enter your Anthropic API key (`sk-ant-...`)
- **OpenAI-compatible** — works with OpenAI, vLLM, Mistral, Groq, Together, DeepSeek, or any OpenAI-compatible API. Enter API key + optional base URL for on-prem endpoints
- **Ollama (local)** — enter the Ollama base URL (default: `http://ollama:11434`)

The wizard stores the configuration as VibOps secrets of your organisation, and the
agent reads them on the next message — no restart, no `.env` edit. They win over
the server's `.env`, which stays the default for the instance (and the only way
to configure a provider before any organisation exists). Until 03/11/2026 the
agent did not read these secrets and this paragraph asked for a restart that
applied nothing.

**Step 2 — Infrastructure type**

Choose what VibOps will manage:

- **Kubernetes Cluster** — connect via VibOps Connect gateway
- **Virtual Machines** — Proxmox VE, Xen Orchestra, or VMware vSphere
- **Both** — Kubernetes clusters and virtual machines

You can add more clusters and hypervisors later in Settings.

**Step 3 — Connect infrastructure**

Depending on your choice:

- **Kubernetes**: enter a gateway name → click Register → copy the token (shown once) and the Helm install command → run it on your cluster → the wizard polls for the gateway heartbeat
- **Hypervisor**: select the type (Proxmox VE / Xen Orchestra / VMware vSphere) → enter the API URL and credentials → click Register

Use the **Skip** button to proceed without waiting for a heartbeat (useful for remote clusters that take longer to connect).

**Step 4 — Notifications (optional)**

Enter a Slack webhook URL to receive GPU alerts, anomaly notifications, and approval requests. Email notifications can be configured later in Settings with SMTP details.

Click **Skip** if you want to set this up later.

**Step 5 — Ready**

A summary of what was configured is shown. Click **Start using VibOps** to enter the dashboard.

---

## 6. Connect your infrastructure

Without this step, the console is empty. VibOps Connect is the bridge between your infrastructure and the console — it discovers your VMs, GPUs, clusters, and starts reporting metrics automatically.

> **Full guide:** [Connect Quick Start](./connect-quickstart.md) — 5 minutes, covers all platforms (K8s, Proxmox, vSphere, XCP-ng, Slurm).

If you skipped the wizard or need to add more sites, use one of these methods:

### Method A — Via the console (recommended)

1. Open the **Fleet** tab and click **"+ Connect Infrastructure"**. The button is
   on that tab only — it is not on the Dashboard.
2. The modal asks *what do you want to connect?* and offers **four** paths:
   **Kubernetes** (on-prem or managed — EKS, GKE, AKS, OKS), **Hypervisor**
   (Proxmox VE, Xen Orchestra, VMware vSphere), **Bare metal server** (iDRAC,
   iLO, XCC over Redfish) and **HPC / Slurm**.
3. For Kubernetes: type a gateway name, pick an environment (`prod`, `staging`,
   `dev`), then click **Connect**. The console registers the gateway and shows
   the `helm install` line to run on the target cluster, with the token and the
   gateway id already filled in.
4. For a hypervisor: enter the API URL and credentials, then **Connect
   Hypervisor**.
5. The modal then polls for the gateway's first heartbeat.

Until 01/10/2026 this section named a button that does not exist
(**"+ Connect Gateway"**), said it was on any tab, offered two choices instead of
four, and called the final button **"Register Gateway"** instead of **Connect**.
Corrected by driving the console in a browser.

> **Check `vibops.coreUrl` in the generated command before running it.** The
> console puts there the address *it* reaches core by: the address in your
> browser when that is not a loopback one, otherwise its own internal URL —
> `http://core:8000` on a Compose install, the in-cluster service on a Helm
> install. That value is right for a gateway inside the same network and wrong
> for a remote site, where it must be the host the gateway will call:
> `https://vibops.mycompany.com`, or `http://SERVER_IP` on a Compose install,
> which answers on port 80 through its reverse proxy. The command says so in a
> comment when the console was opened from `localhost`. Until 01/10/2026 the
> console used the browser's address even through a `kubectl port-forward`, and
> printed `http://localhost:8003`, which no pod can reach.

> **The command stores the token in a Kubernetes Secret** (`kubectl create
> secret … vibops-connect-token`) and passes `vibops.existingSecret`; it does
> not put the token on the Helm command line, where `helm get values` would keep
> it readable. Until 01/10/2026 it did, and this paragraph told the reader to
> prefer Method C for that reason; the two paths now agree.

> **The command leaves the gateway read-only.** `rbac.allowWrite` is `false` by
> default in the chart, so the gateway comes online and reports, and every
> action the agent attempts on that cluster is refused by the API server. Add
> `--set rbac.allowWrite=true` — or one of the `rbac.write.*` families — before
> running it on a cluster the agent is meant to act on. Method C shows where.

> **The onboarding wizard covers the same ground, and step 1 cannot be skipped.**
> On a fresh install with no gateway, logging in opens the five-step wizard, and
> its step 1 (AI provider) offers only **Save & Next** — pick `Ollama (local)` if
> you have no API key, since it needs none. Steps 3 and 4 do have **Skip**. Its
> step 3 registers a gateway exactly as this method does.

### Method B — Via the setup script (local dev)

For a local cluster (kind, minikube, or a reachable K8s context):

```bash
# Register the gateway and start the worker in one command
./scripts/connect-setup.sh --name my-cluster --cluster vibops-dev --start
```

The script:
1. Calls `POST /api/v1/gateways` to register the gateway
2. Saves credentials to `.connect-env` (gitignored)
3. Starts the Connect worker via `docker compose --profile connect`

To reuse existing credentials (if already registered):
```bash
# Credentials are auto-reloaded from .connect-env
./scripts/connect-setup.sh --start
```

### Method C — Helm (production cluster)

Deploy `vibops-connect` on the GPU cluster using the token from the console:

```bash
# 1. Create the token secret on the GPU cluster
kubectl create namespace vibops-connect
kubectl create secret generic vibops-connect-token \
  -n vibops-connect \
  --from-literal=token="<token-from-console>"

# 2. Deploy the Connect worker.
# GATEWAY_ID : l'UUID rendu avec le token a la creation de la passerelle.
# Prometheus et le noeud Slurm se saisissent sur la passerelle dans la
# console, pas ici — le chart ne les rend dans aucun template.
helm upgrade --install vibops-connect ./charts/vibops-connect \
  --namespace vibops-connect \
  --set gateway.id="$GATEWAY_ID" \
  --set gateway.clusterName="$SITE_NAME" \
  --set vibops.coreUrl="https://vibops.mycompany.com" \
  --set vibops.existingSecret="vibops-connect-token" \
  --set rbac.allowWrite=true \
  --wait
```

**`vibops.coreUrl` when Connect runs in the same cluster as VibOps.** The value
above is an ingress host, which is right for a *remote* site. For the cluster
that hosts VibOps itself — the usual first site, and the only one a
single-cluster customer has — there is no need to leave the cluster, and with
the default install there is no ingress to leave through:

```bash
  --set vibops.coreUrl="http://vibops-core.vibops.svc.cluster.local:8000" \
```

Only the ingress form was documented until 01/10/2026, so the first site a
reader connects was the one case the step did not cover. Verified on k3s: the
gateway reported `online`, declared its cluster and sent metrics within forty
seconds.

`gateway.clusterName` (chart 0.29.0 and later) is the name this cluster
declares itself under, and a cluster name is a routing address: the platform
refuses a name another gateway in the same organisation already holds. Left
empty, every in-cluster install declares `in-cluster`, so the second Kubernetes
site collides with the first and appears in the fleet with no cluster — its
metrics arriving all the while. Name it after the site.

**`rbac.allowWrite` decides whether the agent can act on this cluster.** The
chart's ClusterRole is read-only by default — `get`, `list`, `watch` — so a
gateway installed without it comes online, reports everything, and sees every
deploy, scale, restart, delete or drain refused by the API server rather than by
VibOps. Set `--set rbac.allowWrite=true` for a cluster the agent is expected to
operate; it adds the write verbs on the resources the agent manipulates and
never on Secrets or RBAC objects. `rbac.write.workloads`, `rbac.write.exec`,
`rbac.write.networking`, `rbac.write.namespaces`, `rbac.write.schedulerQueues` and
`rbac.write.storage` grant one family at a time instead. Measured on
21/10/2026 with `kubectl auth can-i --list`: `allowWrite: true` grants 87 rules,
21 of them carrying a write verb.

### Method D — Docker, on a host that is not a cluster

Connect does not need Kubernetes. It runs as a plain container anywhere that can
reach core — a hypervisor host, a Slurm login node, a jump box, a VM on the
management VLAN.

```bash
docker run -d --name vibops-connect --restart unless-stopped \
  -e VIBOPS_CORE_URL="https://vibops.mycompany.com" \
  -e VIBOPS_GATEWAY_ID="3f2a…-…-…" \
  -e VIBOPS_TOKEN="kR7…" \
  ghcr.io/davidmacamara-boop/vibops-connect:v0.80.1
```

Those three variables gate start-up: Connect exits immediately without any one
of them, which is deliberate — a gateway that cannot authenticate should stop,
not poll.

That container reports the host itself. To let it see anything else, give it the
credentials for what it should reach:

- **another Kubernetes cluster** — mount a kubeconfig and point `KUBECONFIG` at
  it (`-v ~/.kube/config:/home/vibops/.kube/config:ro`);
- **a hypervisor** (Proxmox VE, vSphere, Xen Orchestra) — enter its API URL and
  credentials on the gateway in the console, not here;
- **bare metal over Redfish** — same, on the gateway.

One gateway covers every site it can reach over the network. Sites it cannot
reach each need their own.

### What each platform needs

The methods above start a gateway. What it then *sees* depends on what you give
it. `docs/connect-quickstart.md` in the install repository covers the same ground
at more length, with the reasoning behind each choice; everything needed to
onboard a site is here.

#### Kubernetes — the cluster Connect runs in

Nothing. Deployed by Helm with the chart's ServiceAccount, Connect reads its own
cluster with no configuration.

#### Kubernetes — other clusters

Give it a kubeconfig. **Every context in the file is enumerated**, so one
kubeconfig with five contexts is five clusters reported by one gateway.

```bash
kubectl create secret generic vibops-kubeconfig \
  --from-file=config=$HOME/.kube/config -n vibops-connect

helm upgrade vibops-connect ./charts/vibops-connect \
  --namespace vibops-connect --reuse-values \
  --set kubeconfig.secretName=vibops-kubeconfig
```

**The two modes are exclusive.** With a kubeconfig mounted, Connect reads the
contexts in it and *only* those — if the local cluster matters, add it to the
file. Without one, it reads the local cluster and only that one.

Reaching those clusters is a separate matter: the pod needs a route to each API
server, and credentials that are still valid. A context Connect cannot reach is
reported as unavailable, not silently skipped.

#### Cluster names are routing addresses

Core decides which gateway runs a job by finding the gateway that declares the
target cluster, so **a cluster name must be unique within an organisation**. Two
sites each calling their cluster `prod` is the natural thing to do and the one
thing that breaks: the job goes to one of the two, and not the one you choose.

Registration refuses it with `409 Conflict`, naming the gateway that already
holds it. Prefix by site and never reuse a bare `prod`:

```
paris-prod      riyadh-prod      lyon-staging
```

#### Hypervisors — Proxmox VE, vSphere, Xen Orchestra

VMs come from a hypervisor's API: the endpoint and its credentials are declared,
there is no discovery step that produces a working connection.

```bash
# Proxmox VE
helm upgrade vibops-connect ./charts/vibops-connect --reuse-values \
  --set proxmox.url="https://pve.paris.local:8006" \
  --set proxmox.user="root@pam" \
  --set proxmox.tokenId="vibops" \
  --set proxmox.token="…" \
  --set gateway.hypervisorName="pve-paris"

# VMware vCenter
helm upgrade vibops-connect ./charts/vibops-connect --reuse-values \
  --set vsphere.host="vcenter.lyon.local" \
  --set vsphere.username="svc-vibops@vsphere.local" \
  --set vsphere.password="…" \
  --set gateway.hypervisorName="vc-lyon"

# Xen Orchestra (XCP-ng / Vates)
helm upgrade vibops-connect ./charts/vibops-connect --reuse-values \
  --set xenOrchestra.url="https://xo.paris.local" \
  --set xenOrchestra.token="…" \
  --set gateway.hypervisorName="xo-paris"
```

There is **no platform type to set** — a hypervisor is detected by the presence
of its URL. And `hypervisorName` is not cosmetic: alert rules and pricing target
a hypervisor by name, so two Proxmox instances without distinct names merge into
one and their VMs are attributed to whichever answered last.

For several hypervisors on one gateway, use the `hypervisors` list instead; each
entry carries its own name. The list and the single-variable form are mutually
exclusive — when `hypervisors` is set, the `proxmox` / `vsphere` /
`xenOrchestra` blocks are ignored.

```yaml
# values-paris.yaml
hypervisors:
  - {type: proxmox, name: pve-paris-a, url: "https://pve-a.paris.local:8006",
     user: root@pam, token_id: vibops, token: "…"}
  - {type: vsphere, name: vc-lyon, url: vcenter.lyon.local,
     user: svc-vibops@vsphere.local, token: "…"}
```

#### Bare metal over Redfish

This is the one that is scanned, and the one where placement matters.

```bash
helm upgrade vibops-connect ./charts/vibops-connect --reuse-values \
  --set networkScan.subnet="10.20.0.0/24" \
  --set networkScan.timeoutMs=500
```

**Set the subnet.** By default Connect derives it from its own address — inside a
Kubernetes pod that is the cluster network, where there is no BMC. The scan then
runs, finds nothing, and reports zero servers, which reads as "this site has no
bare metal" and means "I could not look".

**Naming a subnet does not create a route to it**, and that is the half that gets
forgotten. Either Connect runs on the host network of a machine that already
reaches the management VLAN — the Docker install above, typically on a jump box —
or that VLAN is routed to the pod network. Without one of the two, the address is
right and the packets go nowhere.

The sweep probes 8006, 6443, 443, 9090, 9400, 6817, 3000 and 8080, and
identifies what answers: Redfish BMCs (iDRAC, iLO, including model and firmware),
Proxmox, a Kubernetes API, Prometheus, DCGM exporter, Slurm, Grafana. Every BMC
found is **proposed, not adopted**: it lands unmanaged in the inventory and an
operator confirms it. Reading it then needs credentials, stored as a vault secret
name against the node and resolved at execution — the credential itself is never
stored.

Scanning a customer's network is opt-out, and opting out costs one flag:
`--set networkScan.enabled=false`. Nodes are then declared by hand; nothing else
changes.

#### One gateway, or several

The question that decides the topology is not *"is this the same customer?"* but
**"can this container open a TCP connection to that API?"**

- **It can** — one gateway. Add the contexts to the kubeconfig, add the entries
  to the `hypervisors` list. One Connect serves as many clusters and hypervisors
  as it has routes and credentials for.
- **It cannot** — one gateway per network island, each with its own id and token.
  Routing follows on its own, because core sends each job to the gateway that
  declares the target cluster. All connections stay outbound.

#### What is *not* configured in the chart

**The Slurm head node, the Prometheus URL and mTLS** are properties of the
gateway, entered in the console — which is also what lets you change them without
redeploying. Setting them in `values.yaml` does nothing.

### Verify the gateway is online

In the console, open the **Fleet** tab (second tab in the navigation bar). The gateway should appear in the **Gateways** sub-tab with status **Online** within 30 seconds. The Fleet sub-tab will show the cluster and its GPU metrics.

A gateway that reads **Online** with no cluster beside it has usually hit that
name conflict. `kubectl logs -n vibops-connect deploy/vibops-connect` names the
gateway already holding the name; reinstall with a different
`gateway.clusterName`.

The agent will automatically discover namespaces, deployments and GPU resources on the next
discovery cycle (triggered manually via the status bar or automatically every 5 minutes).

---

## 7. First conversation with the agent

Open the **Agent** chat panel (right side of the console).

Try these prompts to verify everything works:

```
List all Kubernetes namespaces
```
→ The agent resolves your clusters, then proposes `kubectl get namespaces` **and
waits for your confirmation** — the policy engine (ADR 0001) gates `run_kubectl`,
read-only commands included. Confirm, and you get the list. Tool cards appear at
each step.

This said "the agent calls `list_namespaces` and returns the list" until
02/10/2026. There is no `list_namespaces` action anywhere in the product, and the
confirmation step was not mentioned — so the very first prompt a reader types
looked like it had stalled. Corrected by running the four prompts against a live
agent.

```
Show me the GPU status of the cluster
```
→ The agent calls `get_gpu_status`. If Prometheus is not installed, it will offer to install
`kube-prometheus-stack` via Helm.

```
Are there any failing pods?
```
→ The agent calls `get_pod_status` and filters by non-Running state.

```
Give me a health summary of the cluster
```
→ The agent runs `correlate_incident` — combines logs, events, metrics and deployment
status into a single diagnosis.

If the agent responds correctly, your installation is complete.

---

## 8. Invite your team

VibOps uses a three-level hierarchy: **Organisation → Team → Member**.

### Create a team

Open **Admin (⚙) → Teams → New Team**.

Or via API:

```bash
# Get your org ID from Admin → (org name shown at top)
TOKEN="<your-jwt>"
ORG_ID="<your-org-id>"

curl -X POST https://vibops.mycompany.com/api/v1/orgs/$ORG_ID/teams \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "mlops-prod",
    "allowed_namespaces": ["ai-prod", "gpu-prod"],
    "allowed_envs": ["prod", "staging"],
    "allowed_clusters": ["prod-gpu-cluster"],
    "gpu_quota": 16
  }'
```

Team scopes limit what the agent can act on. A developer on a team scoped to `["ai-staging"]`
cannot deploy to `ai-prod` — the agent enforces this at the prompt level.

### Invite a user

Open **Admin (⚙) → Users → Invite User**.

Or via API:

```bash
curl -X POST https://vibops.mycompany.com/api/v1/orgs/$ORG_ID/users \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "username": "alice",
    "email": "alice@mycompany.com",
    "password": "temp-password-change-on-login",
    "is_org_admin": false
  }'
# Note: email is optional but required for password reset by email to work.
```

### Add a member to a team

```bash
curl -X POST https://vibops.mycompany.com/api/v1/orgs/$ORG_ID/teams/$TEAM_ID/members \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"user_id": "<alice-user-id>", "role": "developer"}'
```

### Roles

| Role | Permissions |
|------|-------------|
| `admin` | Full access including team management |
| `developer` | Read + write (deploy, scale, restart, rollback…) |
| `readonly` | Read only — no mutations, no destructive actions |

### Change password

Users can change their own password via **header menu → Change password**,
or via API:

```bash
curl -X PATCH https://vibops.mycompany.com/api/v1/auth/me/password \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"current_password": "old", "new_password": "new-secure-password"}'
```

### Forgot password

Users who have lost their password can reset it from the login page via **Forgot password?**.

**With SMTP configured** — a reset code is sent to the user's email address. The user enters
the code on the login page and sets a new password. Requires `SMTP_HOST` to be set and the
user to have an `email` address in the database.

**Without SMTP (dev mode)** — the reset code is returned directly in the API response and
pre-filled in the UI. Do not use in production.

> **Tip:** always set the `email` field when creating users (see above) — it is the only
> way to receive a password reset link in production.

**Verified end to end on 02/10/2026** against a Mailpit relay on a managed OVH
Kubernetes cluster: request sent, message delivered, subject
`[VibOps] Reset your password`, reset code in the body.

Two defects were in the way until that measurement, both invisible from a
healthy-looking install:

* Core looked the account up without opening the system scope, so under row
  level security (ADR 0047) it found no row and answered `200` with
  `{"dev_token": null}` — which is also the intended answer for an account that
  does not exist, so nothing distinguished the failure from the normal case. No
  email was ever sent on a Helm install. The same cause stopped
  `POST /auth/refresh` from renewing a session (`401 User not found or
  inactive.` for a token issued seconds earlier) and `POST /auth/reset-password`
  from accepting a valid code.
* Core opens its SMTP connection in the request handler, and the chart's
  NetworkPolicy allowed egress only to 5432, 6379 and 53. On a CNI that enforces
  policies the connection simply timed out. The chart now opens the port
  declared in `core.secret.smtpPort` whenever `core.secret.smtpHost` is set, and
  443 for the notification channels core sends from the API.

Neither appears on a Docker Compose install, where core connects as a superuser
the policies do not constrain, nor on a cluster whose CNI ignores NetworkPolicy.

---

## 9. Configuration reference

### Quick reference — what to set at install

| Category | Variable | Auto-generated | Required |
|----------|----------|:--------------:|:--------:|
| **Licence** | `LICENCE_KEY` | | optional — 15-day trial without |
| **Database** | `POSTGRES_PASSWORD`, `DATABASE_URL` | ✓ `make quickstart` | |
| **Security** | `SECRET_KEY`, `JWT_SECRET_KEY`, `VAULT_KEY`, `AUDIT_SIGNING_KEY` | ✓ `make quickstart` | |
| **Auth** | — | | first admin created on the setup page |
| **LLM** | `LLM_PROVIDER`, `LLM_API_KEY` | | ✓ API key required |
| **LLM on-prem** | `LLM_BASE_URL` | | if `LLM_PROVIDER=openai` |
| **LLM local** | `OLLAMA_URL` | default set | if `LLM_PROVIDER=ollama` |
| **Grafana** | `GRAFANA_PASSWORD` | ✓ `make quickstart` | |
| **Git** | `GIT_PROVIDER`, `GIT_TOKEN`, `GIT_URL` | | optional |
| **Datadog** | `DATADOG_API_KEY`, `DATADOG_APP_KEY`, `DATADOG_SITE` | | optional |
| **OpenTelemetry** | `OTEL_EXPORTER_OTLP_ENDPOINT` | | optional — OTLP traces + metrics |
| **Proxmox VE** | `PROXMOX_URL`, `PROXMOX_USER`, `PROXMOX_TOKEN_ID`, `PROXMOX_TOKEN` | | optional — VM management |
| **Xen Orchestra** | `XO_URL`, `XO_TOKEN` | | optional — XCP-ng VM management |
| **SMTP** | `SMTP_HOST`, `SMTP_USER`, `SMTP_PASSWORD` | | optional |
| **Internal** | `CORE_API_URL`, `AGENT_API_URL` | ✓ do not change | |

**Minimum required after `make quickstart`:**
1. `LLM_API_KEY` — your LLM provider API key (not needed if `LLM_PROVIDER=ollama`)
2. nothing else: the first admin is created on the console's setup page

---

### Core environment variables

| Variable | Default | Description |
|----------|---------|-------------|
| `DATABASE_URL` | — | PostgreSQL asyncpg URL |
| `REDIS_URL` | `redis://redis:6379/0` | Redis broker URL |
| `SECRET_KEY` | `change-me` | AES key for the secrets vault — **change in prod** |
| `JWT_SECRET_KEY` | `change-me` | JWT signing key — shared with Agent — **change in prod** |
| `JWT_EXPIRE_HOURS` | `24` | Access token lifetime in hours |
| `AUTH_PASSWORD_HASH` | `""` | legacy — read by no access decision since 14/12/2026; `ALLOW_ANONYMOUS` is the only switch |
| `ALLOW_ANONYMOUS` | `0` | `1` admits token-less requests as the reserved admin, in development only; refused in production. Read by core, agent and console |
| `LICENCE_KEY` | `""` | RS256 JWT licence key — omit for the 15-day trial. `VIBOPS_LICENCE_KEY` is accepted as an alias |
| `VAULT_KEY` | `""` | Fernet key for secret encryption — generate: `python -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"` |
| `AUDIT_SIGNING_KEY` | `""` | Ed25519 seed signing what leaves the instance — audit exports, receipts, anchored chain heads — generate: `openssl rand -base64 32`. Public half on `GET /api/v1/audit/public-key`; a recipient verifies offline with the SDK (`pip install 'vibops[verify]'`, `vibops audit verify-export`). Rotate by moving the old seed to `AUDIT_SIGNING_KEY_PREVIOUS`. Empty: artefacts say "no signing key configured" |
| `APP_ENV` | `development` | `development` \| `production` |
| `LOG_LEVEL` | `INFO` | `DEBUG` \| `INFO` \| `WARNING` \| `ERROR` |
| `CORS_ORIGINS` | `http://localhost:8003` | Comma-separated allowed origins |
| `VIBOPS_URL` | `http://localhost` | Public URL of the console — the invitation links admins hand out (Settings → Users) point at its acceptance page |
| `SMTP_HOST` | `""` | SMTP server hostname — empty disables email sending |
| `SMTP_PORT` | `587` | SMTP port (`587` STARTTLS, `465` SSL) |
| `SMTP_USER` | `""` | SMTP login (e.g. `apikey` for SendGrid) |
| `SMTP_PASSWORD` | `""` | SMTP password or API key |
| `SMTP_FROM` | `""` | Sender address (e.g. `noreply@yourcompany.com`) |

`AUTH_USERNAME` was listed here, and in the chart, and in the installer, and was
read by no line of the product — only a comment in `tenant.py` mentions it.
A setting an operator could change to no effect, with no way to find out.
Removed on 01/10/2026; `tests/test_deployment_env_names.py` now fails if a
deployment file or this guide names a variable nothing reads.

### Agent environment variables

| Variable | Default | Description |
|----------|---------|-------------|
| `LLM_PROVIDER` | `claude` | `claude` \| `openai` (on-prem) \| `ollama` |
| `LLM_MODEL` | `claude-sonnet-5` | Model name — interpreted by the active provider |
| `LLM_API_KEY` | `""` | API key — required for `claude` and `openai`, leave empty for `ollama` |
| `LLM_BASE_URL` | `https://api.openai.com/v1` | On-prem endpoint when `LLM_PROVIDER=openai` (e.g. `http://vllm:8000/v1`) |
| `OLLAMA_BASE_URL` | `http://ollama:11434` | Ollama endpoint when `LLM_PROVIDER=ollama` |
| `NEMOTRON_BASE_URL` | `http://nim:8000/v1` | NVIDIA NIM endpoint |
| `CORE_API_URL` | `http://localhost:8000` | Internal URL of the Core service |
| `INTERNAL_API_KEY` | `""` | Service-to-service auth — must match Core's value |
| `JWT_SECRET_KEY` | `change-me-jwt-secret-in-production` | Must match Core's value |
| `THINKING_MODE` | `auto` | `auto` \| `adaptive` \| `enabled` \| `disabled` — extended thinking, Claude only |
| `THINKING_EFFORT` | `high` | Effort level when thinking is adaptive |
| `THINKING_BUDGET_TOKENS` | `10000` | Thinking budget. **Rejected by Sonnet 5, Opus 5/4.8/4.7 and Fable** — a 400 if sent; those models use `THINKING_MODE=adaptive` |
| `VERIFY_DESTRUCTIVE_ACTIONS` | `true` | Dry-run preview before a destructive action |

`AGENT_MAX_HISTORY` and `AGENT_BUDGET_TOKENS` were documented here until
01/10/2026 with defaults of 20 and 5000. Neither exists anywhere in the product.
An operator who set them changed nothing, and had no way to find out — which is
the worst kind of documented knob. The real thinking settings are the three
`THINKING_*` rows above, and there is no history cap to configure.

### Optional connector variables

| Variable | Description |
|----------|-------------|
| `ARGOCD_SERVER` | ArgoCD server URL |
| `ARGOCD_TOKEN` | ArgoCD API token |
| `AWS_ACCESS_KEY_ID` | AWS credentials for EKS |
| `AWS_SECRET_ACCESS_KEY` | — |
| `AWS_REGION` | AWS region |
| `GIT_TOKEN` | GitHub/GitLab Personal Access Token |
| `GIT_PROVIDER` | `github` or `gitlab` |
| `GITHUB_WEBHOOK_SECRET` | Platform-wide secret, kept for webhook subscriptions created before 14/12/2026; a subscription created since carries its own secret, shown once |
| `DATADOG_API_KEY` | Datadog API key |
| `DATADOG_APP_KEY` | Datadog application key |
| `DATADOG_SITE` | Datadog site (default: `datadoghq.com`, EU: `datadoghq.eu`) |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | OTLP collector endpoint (e.g. `http://otel-collector:4317`) — enables traces + metrics export to Datadog, Grafana, New Relic, etc. |
| `NGC_API_KEY` | NVIDIA NGC key for NIM model pulls |

---

## 10. On-prem LLM (air-gapped / sovereign)

VibOps supports any OpenAI-compatible LLM as a drop-in replacement for Claude.
Recommended for clients who require full data sovereignty (no data leaves the network).

### Supported runtimes

| Runtime | Models | Notes |
|---------|--------|-------|
| vLLM | GLM-4, Mistral, LLaMA 3, Mixtral… | Best tool-use performance |
| Ollama | llama3, mistral, gemma… | Easiest local setup |
| TGI (HuggingFace) | Any HF model | Requires OpenAI-compatible mode |

### Configuration (Docker Compose)

```bash
# In .env
LLM_PROVIDER=openai
LLM_MODEL=glm-4
LLM_BASE_URL=http://glm.ai-infra.local:8000/v1
LLM_API_KEY=                             # leave empty if no auth
```

### Configuration (Helm)

```yaml
agent:
  env:
    LLM_PROVIDER: "openai"
    LLM_MODEL: "glm-4"
    LLM_BASE_URL: "http://glm.ai-infra.svc.cluster.local:8000/v1"
  secret:
    llmApiKey: ""
```

For Ollama:
```yaml
agent:
  env:
    LLM_PROVIDER: "ollama"
    LLM_MODEL: "llama3:8b"
    OLLAMA_BASE_URL: "http://ollama.ai-infra.svc.cluster.local:11434"
```

### Limitations

- **Extended thinking** (chain-of-thought) is Claude-only — disabled automatically for other providers
- **Tool-use quality** varies significantly by model — Claude Sonnet/Opus outperforms open models on complex multi-tool tasks; validate your target model before go-live
- **Raise the timeout on CPU-only inference.** The agent sends a system prompt
  carrying several hundred tool definitions, and processing that prompt alone
  exceeds a minute on a small model without a GPU. Measured on 02/10/2026 with
  `qwen2.5:3b` on four vCPUs: the agent gave up with `openai.APITimeoutError`,
  while the same model answered a bare prompt in four seconds. With the setting
  raised, the same question came back in **128 seconds** — above the default, so
  that path cannot answer at all until you raise it. Set
  `LLM_TIMEOUT_SECONDS` (`.env`) or `agent.env.LLM_TIMEOUT_SECONDS` (Helm) —
  default `120`. Until that release the value was fixed in the code, so this
  path had nothing to adjust.
- **A call has a deadline of its own.** `LLM_TIMEOUT_SECONDS` bounds the silence
  between two reads, not the call: a backend that keeps the connection alive
  and never finishes is not cut by it. `LLM_CALL_DEADLINE_SECONDS` — default
  `150`, never below `LLM_TIMEOUT_SECONDS`, `0` to disable — is the longest one
  model call may last. Past it the operator reads that the backend did not
  finish answering, instead of watching a turn that never ends. A wait the
  backend asks for on a rate limit does not count against it.
- **A GPU is the real answer** for an on-prem model driving this many tools; the
  timeout makes CPU inference possible, not comfortable.

---

## 11. Billing model

VibOps uses a **split billing model**:

| Cost | Who pays | How |
|------|----------|-----|
| **Anthropic API** (LLM tokens) | Client | Directly on the client's Anthropic account |
| **VibOps licence** | Client | Invoiced by VibOps (monthly flat + GPU/hr) |

The client brings their own Anthropic API key. VibOps has no visibility into the client's
Anthropic usage or costs. The client controls their own spend caps and rate limits.

When using an on-prem LLM (`LLM_PROVIDER=openai` or `ollama`), no Anthropic key is needed
and LLM inference costs are absorbed by the client's own GPU infrastructure.

---

## 12. LLM Inference Proxy

VibOps includes a transparent OpenAI-compatible proxy (port 8004) that sits between your AI agents and your LLM inference servers. It tracks every inference with per-agent cost attribution.

### Why use it

- **FinOps per agent** — which agent costs how much in GPU
- **Budget enforcement** — block agents that exceed their monthly spend limit
- **Model policy** — control which agent can use which LLM model
- **Anomaly detection** — alert on cost spikes, request surges, error rate jumps

### Configuration

Set the backend routing in `.env`:

```bash
# Map model name prefixes to upstream LLM servers
BACKENDS='{"mistral": "http://vllm-mistral:8000", "llama": "http://vllm-llama:8001"}'

# Fallback if no prefix matches
DEFAULT_BACKEND_URL=http://ollama:11434
```

### Usage

Point your AI agents (n8n, LangChain, CrewAI, Dify, or any OpenAI-compatible client) to the proxy:

```bash
# Change your agent's base URL
OPENAI_BASE_URL=http://127.0.0.1:8004/v1   # see “reaching it” below

# Add headers for agent attribution
curl -X POST http://127.0.0.1:8004/v1/chat/completions \
  -H "X-VibOps-Agent-Id: pricing-agent-v2" \
  -H "X-VibOps-Team: supply-chain" \
  -d '{"model": "mistral:7b", "messages": [...]}'
```

Results are visible in the console under **FinOps → Agent LLM Usage**.

### Verify

```bash
curl http://127.0.0.1:8004/health
# → {"status":"ok","backend":"http://ollama:11434"}

curl http://127.0.0.1:8004/v1/models
# → lists available models from all backends
```

### Reaching it from another machine

The proxy is published on **`127.0.0.1:8004` only**, and that is deliberate:
**it does not authenticate its callers.** It relays to your inference servers and
attributes cost from an `X-VibOps-Agent-Id` header it takes on trust. Exposed to
the network, anyone could spend your inference budget under any agent's name.

So an agent on another machine reaches it one of two ways, both your decision:

- **A route on the reverse proxy**, with whatever authentication you put in front
  of it — Caddy supports basic auth, mTLS and forward-auth.
- **An SSH tunnel** from the machine running the agent:
  `ssh -L 8004:127.0.0.1:8004 user@SERVER_IP`.

Until 02/10/2026 this section said `http://SERVER_IP:8004` and the service was
published on no port at all: all four commands above returned 000, on a healthy
installation. Only `http://llm-proxy:8004/health` answered, from inside the
Docker network. Measured on an amd64 host.

---

## 13. Upgrading

### Docker Compose

```bash
make update   # refreshes the clone, pulls the images, recreates, runs make check
```

**The upgrade comes from the repository, not from the registry.** The compose
file you installed from pins every image by digest — deliberately, since a tag is
a pointer its owner can move. `docker compose pull` on a digest therefore always
returns the same bytes. `make update` refreshes the clone first (`git pull
--ff-only`), which brings the new compose file and its new digests, and only then
pulls. Your `.env` and `Caddyfile` are untracked and are never touched.

If you installed with `install.sh` rather than from a clone, there is no
repository to refresh: fetch the new `docker-compose.yml` from
`https://vibops.ai/docker-compose.yml` before running `make update`, and check
its checksum against `https://vibops.ai/SHA256SUMS`.

### Helm (quick reference)

```bash
git -C vibops-install pull          # refresh the chart you installed from
helm upgrade vibops ./helm/vibops -n vibops -f my-values.yaml --wait
```

Alembic migrations run automatically on startup (Docker Compose: on core start; Helm: via init container).

---

## 14. Troubleshooting

If something isn't working after installation, generate a debug bundle:

```bash
make debug
```

This produces a `vibops-debug-YYYY-MM-DD-HHMMSS.tar.gz` file containing:
- System info (OS, CPU, RAM, disk, clock and time synchronisation, Docker version)
- Container status, restart counts, exit codes, health-check output and resource usage
- Logs (last 6 hours per service, 5,000 lines at most)
- Core health check result, PostgreSQL readiness and schema revision
- Reachability of the model endpoint from the agent container (DNS, TCP, TLS)
- Environment configuration: variable names, with secrets shown only as set or empty

**Nothing is sent.** The archive stays on the machine, and it is built to be
handed over from a site the vendor cannot reach:

- Every file is redacted before it is archived: secret values, credentials in
  URLs, tokens, e-mail addresses, IP and MAC addresses, and the host names your
  `.env` and `Caddyfile` declare. Pseudonyms are stable (`ip-priv-3` is the same
  machine in every log).
- The archive is then checked a second time. If the value of a secret from
  `.env` or a declared host name is still in it, no archive is written.
- A `vibops-debug-….mapping.txt` file is written beside the archive. It maps the
  pseudonyms back and is **not** part of the archive: keep it.

The script cannot know a customer or project name that appears in a log line.
Mask those yourself, widen the log window if needed, and read the result before
it leaves:

```bash
make debug ARGS="--since 24h --mask Acme --mask projet-x"
tar -xzf vibops-debug-*.tar.gz && less vibops-debug-*/README.txt
```

Not collected: database rows, the audit log, backups, volume contents. Then send
the archive to **david@vibops.ai** through the channel your security policy allows.

### Common issues

| Symptom | Likely cause | Fix |
|---------|-------------|-----|
| `make check` fails on core | Database not ready or migration error | `docker compose logs core` — check for Alembic errors |
| Agent returns empty responses, or restarts in a loop | `LLM_API_KEY` not set or invalid | Check `.env`, then `docker compose up -d agent` — `restart` does not re-read `.env` |
| Console loads but chat doesn't work | Agent not healthy | `docker compose logs agent` — check LLM provider connectivity |
| `docker compose pull` fails with 401 | The images are public, so this is not a missing token: either the tag does not exist, or your Docker is sending stale ghcr.io credentials | Check the tag against the [releases](https://github.com/VibOpsai/vibops-install/tags), then `docker logout ghcr.io` and retry |
| GPU cluster not appearing in Fleet | Gateway not connected | Check gateway logs on the cluster side, verify outbound HTTPS to VibOps server |

---

## 15. Uninstalling

### Docker Compose

```bash
docker compose down -v    # -v removes named volumes (PostgreSQL data)
```

Remove images:
```bash
docker compose down --rmi all
```

### Helm

```bash
helm uninstall vibops -n vibops
kubectl delete namespace vibops
```

**The two lines do different things, and the first one deliberately keeps your
data.** `helm uninstall` removes the release but leaves two volumes behind:

| Volume | Kept because |
|--------|--------------|
| `data-vibops-db-0` | It comes from the StatefulSet's `volumeClaimTemplate`, which Kubernetes does not delete with its owner |
| `vibops-backups` | A plain PVC, so it *would* have gone with the release — it carries `helm.sh/resource-policy: keep` precisely so it does not |

Both are the right default: an uninstall must not destroy a database, and it
must not destroy the backups either — those are what you need if the uninstall
was the mistake. It also means both volumes keep being billed on a cloud
provider until you remove them.

Measured on 03/10/2026 on a managed OVH cluster: four claims before (20 Gi
database, 20 Gi backups, 10 Gi agent training data, 1 Gi console), two after.
Deleting the namespace is what releases them:

```bash
kubectl -n vibops get pvc            # before deleting the namespace — take your backups off the cluster first
kubectl delete namespace vibops      # releases the remaining volume
kubectl get pv | grep vibops         # must print nothing
```

> With an **external** database, neither command touches it. Drop the `vibops`
> database yourself if you want it gone.
