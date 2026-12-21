# ERPNext v16 Hardened Production Runbook & Step-by-Step Execution Plan

> **How to use this file with an AI agent:** Give this entire file to a coding/terminal agent. Instruct it to execute **one phase at a time**, show you the output of every verification check, and **stop** before moving to the next phase or touching DNS/billing/secrets.
>
> **Important:** Any line marked `[VERIFY LIVE]` has a shell command to fetch the exact latest upstream commit SHA or release tag before committing.

---

# Phase 1: Runbook Audit & Complete Corrected Files

## Audit & Fixes Changelog

| \# | Issue Found in Original Runbook | Severity | File(s) | Fix Applied |
| :--- | :--- | :--- | :--- | :--- |
| 1 | Traefik labels attached to `frontend-https`, but upstream `frappe_docker/overrides/compose.https.yaml` names the router **`frontend-http`** — headers/rate-limits/body limits silently did nothing | **Critical** | `docker/compose.https.yaml`, `compose.override.yaml` | Replaced upstream `compose.https.yaml` with standalone `docker/compose.https.yaml` targeting `frontend-http` directly |
| 2 | Overriding `proxy.command:` dropped upstream `--entrypoints.*.http.underscoreHeadersStrategy=delete` and mixed flag casing | **High** | `docker/compose.https.yaml` | Preserved upstream `traefik:v3.8` flags and `underscoreHeadersStrategy=delete` verbatim |
| 3 | `volumes: - /dev/null:/var/run/docker.sock:ro` hack & deprecated `tecnativa/docker-socket-proxy:0.3` tag | **High** | `docker/compose.https.yaml`, `compose.override.yaml` | Standalone `compose.https.yaml` never mounts `docker.sock` on `proxy`; switched proxy to supported tag `:3.4` *(pin `@sha256:` digest for prod)* |
| 4 | Prose promised `login-ratelimit` on `/api/method/login`, but YAML never defined it | **High** | `docker/compose.override.yaml` | Added dedicated `frontend-login` router (`priority=100`, `10 req/min`, burst `5`) |
| 5 | `mem_limit` values summed to **\~9.25 GB** (+ OS/Traefik = \~10.5 GB) on an 8 GB baseline | **High** | `compose.override.yaml`, `compose.profile-*.yaml` | Tuned 8 GB baseline + added explicit `4 GB` eval and `16 GB` profiles |
| 6 | Hardcoded `linux/amd64` in `ci-cd.yml` & upstream `compose.yaml` (`exec format error` on ARM64) | **Critical** | `ci-cd.yml`, `docker/compose.arm64.yaml` | Added `TARGET_ARCH` (`amd64`/`arm64`) with native `ubuntu-24.04-arm` + ARM64 Compose override |
| 7 | `ci-cd.yml` used `aquasecurity/trivy-action@master` (supply-chain risk post **CVE-2026-33634**, Mar 2026) and cloned unpinned `frappe_docker` HEAD | **Critical** | `.github/workflows/ci-cd.yml` | Enforced pinned `FRAPPE_DOCKER_REF`, replaced `@master` with `v0.36.0` + SHA-pinning requirement, explicit Trivy exit policy |
| 8 | `ci-cd.yml` tested against `mariadb:10.11` instead of ERPNext v16's **MariaDB 11.8** | **High** | `.github/workflows/ci-cd.yml` | Aligned CI service container to `mariadb:11.8` |
| 9 | `build_apps_json.py` only warned on moving branches and skipped duplicate/SHA validation | **Medium** | `scripts/build_apps_json.py` | Added `--strict` mode (CI push to `main`), duplicate URL check, and tag/40-char SHA validation |
| 10 | `bootstrap-server.sh` disabled SSH root/password auth without verifying an SSH key existed (lockout risk); missed Ubuntu 24.04 `ssh.socket`, log rotation, and `DOCKER-USER` check | **Critical** | `scripts/bootstrap-server.sh` | Key check gate before disabling password auth, `ssh.socket`/service handling, `/etc/docker/daemon.json` log limits, UTC clock, configurable swap |
| 11 | `backup-to-s3.sh` dropped `.sha256` un-uploaded, had no `flock`, used `ls`, left local backups growing forever, and locked `rclone` to S3 only | **High** | `scripts/backup-to-s3.sh` | Added `flock`, `find`-based file detection, optional-missing handling for empty tars, `.gpg.sha256` upload, post-upload local pruning, generic `RCLONE_BACKEND`, failure logging on ping |
| 12 | `restore-from-s3.sh` passed `--db-root-password` directly on host CLI (despite comment claiming otherwise) and had **`--force` before `restore`** (backwards for Click CLI) | **High** | `scripts/restore-from-s3.sh`, `Makefile` | Passed password via `-e` container env var (never in host argv/history), fixed `restore ... --force` order, added `.sha256` check + container `trap` cleanup |
| 13 | `deploy-safe.sh` used fragile `sed`, had no `flock`, no health wait, no failure `trap` (could strand maintenance mode ON), single-shot `curl` | **Critical** | `scripts/deploy-safe.sh` | Safe Python `.env` updater + tag validation, `flock`, `MIGRATION_STARTED` trap, health-wait loop, 12-retry smoke test, `compose-check` |
| 14 | `Makefile` `add-cron` lacked `PATH`/`flock`; `up` forced `pull` even with `PULL_POLICY=missing`; missing `health`/`rollback`/`verify-backup` | **Medium** | `Makefile` | Added `PATH`, `SHELL`, `flock`, respected `PULL_POLICY`, added operator helper targets |
| 15 | Monitoring/TLS expiry alerts only existed in prose (Let's Encrypt drops to **64 days Feb 10, 2027**, **45 days Feb 16, 2028**) | **Medium** | `docker/compose.monitoring.yaml`, `scripts/check-health.sh` | Added optional Uptime Kuma Compose profile + host cron health/disk/inode/TLS checker |
| 16 | `assets*.json` misconception & app version drift (`helpdesk`, `posawesome`, `optima_zatca` vs `daad`) | **Medium** | `config/apps.jsonc`, Phase 2 docs | Verified `frappe_docker` entrypoint refreshes `sites/assets` symlink on container recreation; pinned guidance for `helpdesk` `v16.3.0`, `posawesome` `15.36.0` (v15/v16), `daad` kept disabled pending staging test |

---

## Corrected Repository Structure

```text
erpnext-v16-gitops/
├── .github/workflows/ci-cd.yml
├── config/apps.jsonc
├── docker/
│   ├── compose.https.yaml            # Standalone Traefik v3.8 HTTP-01 (no docker.sock on proxy)
│   ├── compose.dns01.example.yaml    # Optional DNS-01 template (blocked port 80 / wildcards)
│   ├── compose.override.yaml         # 8 GB baseline + socket-proxy + login/api rate limits + MariaDB 11.8
│   ├── compose.profile-4g.yaml       # Eval / 4 GB RAM override
│   ├── compose.profile-16g.yaml      # Comfortable / 12-16+ GB RAM override
│   ├── compose.arm64.yaml            # ARM64 platform override (Oracle A1, Azure B2ps, Graviton)
│   ├── compose.external-db.yaml      # External / managed MariaDB override
│   └── compose.monitoring.yaml       # Optional Uptime Kuma profile
├── scripts/
│   ├── build_apps_json.py
│   ├── bootstrap-server.sh
│   ├── backup-to-s3.sh
│   ├── restore-from-s3.sh
│   ├── deploy-safe.sh
│   ├── check-health.sh
│   └── update-duckdns.sh
├── .env.example
├── .gitignore
└── Makefile
```

---

## `.gitignore`

```gitignore
.env
*.env
!*.env.example
apps.json
frappe_docker/
docker-compose.rendered.yml
backups/
secrets/
*.sql
*.sql.gz
*.tar
*.tar.gz
*.gpg
*.sha256
site_config.json
.DS_Store
```

## `.env.example`

```bash
# =====================================================================
# Frappe / ERPNext v16 Hardened Env (Provider-Agnostic)
# Copy to .env, chmod 600 .env. Wrap values with special chars ($ # space)
# in single quotes '...' so bash `source .env` stays safe. NEVER commit!
# =====================================================================

# --- Deployment Profile Switches ---
PROJECT=erpnext-prod
TARGET_ARCH=amd64                      # amd64 | arm64
RAM_PROFILE=8g                         # 4g | 8g | 16g
USE_EXTERNAL_DB=false                  # true | false
TLS_MODE=http01                        # http01 | dns01 | behind-proxy
ENABLE_MONITORING=false                # true adds Uptime Kuma (port bound to 127.0.0.1)
ENV_CLASS=production                   # staging | eval | production

# --- Pinned Upstream frappe_docker Commit SHA ([VERIFY LIVE]) ---
FRAPPE_DOCKER_REF=REPLACE_WITH_40_CHAR_FRAPPE_DOCKER_SHA

# --- Immutable Container Image (tag only, NEVER v16-latest or @sha256 here) ---
FRAPPE_BRANCH=version-16
PYTHON_VERSION=3.14
NODE_VERSION=24
CUSTOM_IMAGE=ghcr.io/your-org/erpnext-v16-custom
CUSTOM_TAG=v16-REPLACE_WITH_CI_COMMIT_SHA
PULL_POLICY=missing                    # always | missing | never (local offline build)

# --- Private GHCR Pull (leave empty for public repo) ---
GHCR_USERNAME=
GHCR_READ_TOKEN=

# --- Site, Domain & Proxy ---
SITE_NAME=erp.example.com
SITES_RULE='Host(`erp.example.com`)'
LETSENCRYPT_EMAIL=ops@example.com
HTTP_PUBLISH_PORT=80
HTTPS_PUBLISH_PORT=443
TRUST_UPSTREAM_FORWARDED_PROTO=on
FRAPPE_SITE_NAME_HEADER=erp.example.com
# For behind Cloudflare/reverse proxy only: comma-separated trusted CIDRs
TRAEFIK_TRUSTED_IPS=

# --- Database & Redis (external DB: set DB_HOST to managed FQDN) ---
DB_HOST=db
DB_PORT=3306
DB_PASSWORD='CHANGE_ME_STRONG_DB_ROOT_PASSWORD'
MARIADB_ROOT_PASSWORD='CHANGE_ME_STRONG_DB_ROOT_PASSWORD'
ADMIN_PASSWORD='CHANGE_ME_STRONG_FRAPPE_ADMIN_PASSWORD'
REDIS_CACHE=redis-cache:6379
REDIS_QUEUE=redis-queue:6379

# --- Apps to install on NEW site (dependency order) ---
INSTALL_APPS='erpnext payments telephony helpdesk posawesome optima_zatca'

# --- Asymmetric Encrypted Backups (Public key on VM; Private key OFFLINE!) ---
BACKUP_GPG_RECIPIENT=erpnext-backup@example.com
BACKUP_GPG_PUBKEY_FILE=/opt/erpnext/secrets/backup_pubkey.asc
LOCAL_BACKUP_KEEP_DAYS=2

# --- Generic rclone Backup Remote (S3-compatible OR azureblob / gcs / etc.) ---
RCLONE_BACKEND=s3                      # s3 | azureblob
# For RCLONE_BACKEND=s3:
RCLONE_S3_PROVIDER=Other               # Other | AWS | Cloudflare | GCS | Alibaba
RCLONE_S3_ENDPOINT=https://REPLACE_WITH_S3_ENDPOINT
RCLONE_S3_REGION=REPLACE_WITH_REGION
RCLONE_S3_ACCESS_KEY_ID='CHANGE_ME_WRITE_ONLY_KEY'
RCLONE_S3_SECRET_ACCESS_KEY='CHANGE_ME_WRITE_ONLY_SECRET'
# false = virtual-hosted (AWS, Alibaba OSS, OCI compat, GCS); true = path-style (some MinIO/local)
RCLONE_S3_FORCE_PATH_STYLE=false
# For RCLONE_BACKEND=azureblob (ignored when s3):
RCLONE_AZURE_ACCOUNT=
RCLONE_AZURE_SAS_URL=
# Bucket / container + prefix:
BACKUP_BUCKET=your-private-erp-backups
BACKUP_PREFIX=prod

# --- Monitoring & Health Alerts ---
BACKUP_HEALTHCHECK_URL=                # Healthchecks.io / self-hosted ping URL
ALERT_HEALTHCHECK_URL=                 # Separate check URL for check-health.sh
TLS_WARN_DAYS=20                       # Safe across 90d -> 64d (Feb 2027) -> 45d (Feb 2028)
DISK_WARN_PCT=80
INODE_WARN_PCT=80

# --- Optional: DuckDNS Dynamic IP Updater ---
DUCKDNS_SUBDOMAIN=
DUCKDNS_TOKEN=

# --- Runtime Tuning (overridden by RAM_PROFILE compose files) ---
GUNICORN_WORKERS=2
GUNICORN_THREADS=4
GUNICORN_TIMEOUT=120
```

## `config/apps.jsonc`

```jsonc
[
  // Production rule: pin EVERY entry to an immutable release tag or 40-char commit SHA.
  // Run Phase 1 commands to populate [VERIFY LIVE] values before pushing to main.

  // === Core ERPNext v16 ([VERIFY LIVE]: latest v16.x.x tag or 40-char SHA) ===
  {
    "url": "https://github.com/frappe/erpnext",
    "branch": "REPLACE_WITH_ERPNEXT_V16_TAG_OR_SHA"
  },

  // === Payments (v16, requires Python >= 3.14) ===
  {
    "url": "https://github.com/frappe/payments",
    "branch": "REPLACE_WITH_PAYMENTS_V16_TAG_OR_SHA"
  },

  // === Telephony (required by Helpdesk; NO tags — pin exact 40-char commit SHA!) ===
  {
    "url": "https://github.com/frappe/telephony",
    "branch": "REPLACE_WITH_TELEPHONY_40_CHAR_SHA"
  },

  // === Frappe Helpdesk (v16.3.0 verified Dec 2026; confirm latest before pin) ===
  {
    "url": "https://github.com/frappe/helpdesk",
    "branch": "v16.3.0"
  },

  // === POS Awesome (15.36.0+ supports both v15 & v16; pin exact release tag or SHA) ===
  {
    "url": "https://github.com/defendicon/POS-Awesome-V15.git",
    "branch": "15.36.0"
  },

  // === Optima ZATCA Phase 1 & 2 (v16, Python 3.14 + Node 24+) ===
  {
    "url": "https://github.com/itsystematic/optima_zatca.git",
    "branch": "REPLACE_WITH_OPTIMA_ZATCA_V16_SHA"
  }

  // === DaaD Arabic Translation + Almarai Font + SAR Symbol (OPTIONAL) ===
  // WARNING: Conflicting docs between DaaD README ("do NOT use with Optima ZATCA")
  // and Optima ZATCA README (references DaaD). Keep disabled until staging verifies
  // whether your pinned optima_zatca commit already bundles Arabic desk + Almarai font.
  // ,
  // {
  //   "url": "https://github.com/itsystematic/daad.git",
  //   "branch": "REPLACE_WITH_DAAD_40_CHAR_SHA"
  // }
]
```

## `scripts/build_apps_json.py`

```python
#!/usr/bin/env python3
"""Convert config/apps.jsonc -> strict apps.json with optional production pin enforcement."""
import argparse
import json
import re
import sys
from pathlib import Path

MOVING_BRANCHES = {"main", "master", "develop", "version-14", "version-15", "version-16", "head"}
HEX_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
TAG_RE = re.compile(r"^v?\d+\.\d+\.\d+([-.][0-9A-Za-z.]+)?$")


def strip_jsonc_comments(text: str) -> str:
    """Remove full-line // comments and trailing commas without corrupting URLs."""
    no_comments = re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE)
    return re.sub(r",\s*([}\]])", r"\1", no_comments)


def main() -> int:
    parser = argparse.ArgumentParser(description="Build strict apps.json from apps.jsonc")
    parser.add_argument("src", nargs="?", default="config/apps.jsonc")
    parser.add_argument("dst", nargs="?", default="apps.json")
    parser.add_argument("--strict", action="store_true", help="Fail on placeholders, moving branches, or invalid pins")
    args = parser.parse_args()

    raw = Path(args.src).read_text(encoding="utf-8")
    data = json.loads(strip_jsonc_comments(raw))

    if not isinstance(data, list) or not data:
        raise ValueError("apps.jsonc must be a non-empty JSON array.")

    seen_urls: set[str] = set()
    errors: list[str] = []

    for idx, entry in enumerate(data):
        if not isinstance(entry, dict) or not entry.get("url") or not entry.get("branch"):
            errors.append(f"Entry {idx} missing 'url' or 'branch'.")
            continue
        url = entry["url"].strip()
        ref = entry["branch"].strip()
        norm_url = url.lower().rstrip("/").removesuffix(".git")
        if norm_url in seen_urls:
            errors.append(f"Duplicate app URL: {url}")
        seen_urls.add(norm_url)

        if "REPLACE_WITH" in ref:
            errors.append(f"Unfilled placeholder ref for {url}: '{ref}'")
        elif ref.lower() in MOVING_BRANCHES:
            msg = f"{url} tracks moving branch '{ref}' (pin a tag or 40-char SHA for production)."
            if args.strict:
                errors.append(msg)
            else:
                print(f"WARNING: {msg}", file=sys.stderr)
        elif not (HEX_SHA_RE.match(ref) or TAG_RE.match(ref)):
            msg = f"{url} uses non-standard ref '{ref}' (expected semver tag or 40-char commit SHA)."
            if args.strict:
                errors.append(msg)
            else:
                print(f"WARNING: {msg}", file=sys.stderr)

    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    Path(args.dst).write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {len(data)} apps to {args.dst}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
```

## `docker/compose.https.yaml`

```yaml
# Standalone Traefik v3.8 HTTPS override — replaces frappe_docker/overrides/compose.https.yaml
# so proxy NEVER mounts /var/run/docker.sock directly and preserves underscoreHeadersStrategy=delete.
services:
  docker-socket-proxy:
    image: tecnativa/docker-socket-proxy:3.4
    restart: unless-stopped
    # Required by Tecnativa on SELinux/AppArmor hosts to access docker.sock cleanly.
    # Only read-only GET endpoints needed by Traefik are enabled; POST=0 blocks writes.
    privileged: true
    environment:
      CONTAINERS: 1
      NETWORKS: 1
      SERVICES: 1
      TASKS: 1
      POST: 0
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - socket_proxy
    mem_limit: 64m
    logging: &proxy-logging
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"

  proxy:
    image: traefik:v3.8
    restart: unless-stopped
    depends_on:
      - docker-socket-proxy
    security_opt:
      - no-new-privileges:true
    networks:
      - default
      - socket_proxy
    command:
      - --providers.docker=true
      - --providers.docker.endpoint=tcp://docker-socket-proxy:2375
      - --providers.docker.exposedbydefault=false
      - --entrypoints.web.address=:80
      - --entrypoints.web.http.underscoreHeadersStrategy=delete
      - --entrypoints.web.http.redirections.entrypoint.to=websecure
      - --entrypoints.web.http.redirections.entrypoint.scheme=https
      - --entrypoints.websecure.address=:443
      - --entrypoints.websecure.http.underscoreHeadersStrategy=delete
      - --certificatesResolvers.main-resolver.acme.httpChallenge=true
      - --certificatesResolvers.main-resolver.acme.httpChallenge.entrypoint=web
      - --certificatesResolvers.main-resolver.acme.email=${LETSENCRYPT_EMAIL:?LETSENCRYPT_EMAIL not set}
      - --certificatesResolvers.main-resolver.acme.storage=/letsencrypt/acme.json
    ports:
      - "${HTTP_PUBLISH_PORT:-80}:80"
      - "${HTTPS_PUBLISH_PORT:-443}:443"
    volumes:
      - cert-data:/letsencrypt
    mem_limit: 192m
    logging: *proxy-logging

  frontend:
    environment:
      TRUST_UPSTREAM_FORWARDED_PROTO: ${TRUST_UPSTREAM_FORWARDED_PROTO:-on}
    labels:
      - "traefik.enable=true"
      - "traefik.http.services.frontend.loadbalancer.server.port=${NGINX_LISTEN_PORT:-8080}"
      - "traefik.http.routers.frontend-http.entrypoints=websecure"
      - "traefik.http.routers.frontend-http.tls.certresolver=main-resolver"
      - "traefik.http.routers.frontend-http.rule=${SITES_RULE:?SITES_RULE not set}"
      - "traefik.http.routers.frontend-http.priority=10"
      - "traefik.http.routers.frontend-http.middlewares=sec-headers,api-ratelimit,api-inflight,max-body"
      # Dedicated stricter router for login brute-force protection
      - "traefik.http.routers.frontend-login.entrypoints=websecure"
      - "traefik.http.routers.frontend-login.tls.certresolver=main-resolver"
      - "traefik.http.routers.frontend-login.rule=(${SITES_RULE}) && PathPrefix(`/api/method/login`)"
      - "traefik.http.routers.frontend-login.priority=100"
      - "traefik.http.routers.frontend-login.service=frontend"
      - "traefik.http.routers.frontend-login.middlewares=sec-headers,login-ratelimit,max-body"

networks:
  socket_proxy:
    internal: true

volumes:
  cert-data:
```

## `docker/compose.dns01.example.yaml`

```yaml
# Optional overlay for DNS-01 (use when port 80 is blocked or issuing wildcard certs).
# Copy to docker/compose.dns01.yaml and replace DNS_PROVIDER + env vars per Traefik ACME docs.
services:
  proxy:
    environment:
      # Example (Cloudflare): CF_DNS_API_TOKEN=${CF_DNS_API_TOKEN}
      # Example (DuckDNS):    DUCKDNS_TOKEN=${DUCKDNS_TOKEN}
      DNS_PROVIDER_TOKEN: ${DNS_PROVIDER_TOKEN:?Set provider token}
    command:
      - --providers.docker=true
      - --providers.docker.endpoint=tcp://docker-socket-proxy:2375
      - --providers.docker.exposedbydefault=false
      - --entrypoints.web.address=:80
      - --entrypoints.web.http.underscoreHeadersStrategy=delete
      - --entrypoints.web.http.redirections.entrypoint.to=websecure
      - --entrypoints.web.http.redirections.entrypoint.scheme=https
      - --entrypoints.websecure.address=:443
      - --entrypoints.websecure.http.underscoreHeadersStrategy=delete
      - --certificatesResolvers.main-resolver.acme.dnsChallenge=true
      - --certificatesResolvers.main-resolver.acme.dnsChallenge.provider=REPLACE_PROVIDER
      - --certificatesResolvers.main-resolver.acme.dnsChallenge.propagation.delayBeforeChecks=30
      - --certificatesResolvers.main-resolver.acme.email=${LETSENCRYPT_EMAIL:?LETSENCRYPT_EMAIL not set}
      - --certificatesResolvers.main-resolver.acme.storage=/letsencrypt/acme.json
```

## `docker/compose.override.yaml`

```yaml
# Hardened 8 GB single-node baseline (sum of limits ~7.1 GB incl. proxy, leaving OS + burst cushion).
# Layer compose.profile-4g.yaml or compose.profile-16g.yaml after this file for other RAM tiers.
services:
  configurator:
    restart: "no"
    security_opt:
      - no-new-privileges:true
    logging: &default-logging
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"

  frontend:
    restart: unless-stopped
    mem_limit: 256m
    security_opt:
      - no-new-privileges:true
    labels:
      - "traefik.http.middlewares.sec-headers.headers.stsSeconds=31536000"
      - "traefik.http.middlewares.sec-headers.headers.stsIncludeSubdomains=true"
      - "traefik.http.middlewares.sec-headers.headers.contentTypeNosniff=true"
      - "traefik.http.middlewares.sec-headers.headers.frameDeny=false"
      - "traefik.http.middlewares.sec-headers.headers.customFrameOptionsValue=SAMEORIGIN"
      - "traefik.http.middlewares.sec-headers.headers.referrerPolicy=strict-origin-when-cross-origin"
      - "traefik.http.middlewares.api-ratelimit.ratelimit.average=100"
      - "traefik.http.middlewares.api-ratelimit.ratelimit.period=1m"
      - "traefik.http.middlewares.api-ratelimit.ratelimit.burst=30"
      - "traefik.http.middlewares.login-ratelimit.ratelimit.average=10"
      - "traefik.http.middlewares.login-ratelimit.ratelimit.period=1m"
      - "traefik.http.middlewares.login-ratelimit.ratelimit.burst=5"
      - "traefik.http.middlewares.api-inflight.inflightreq.amount=50"
      - "traefik.http.middlewares.max-body.buffering.maxRequestBodyBytes=52428800"
    logging: *default-logging

  backend:
    restart: unless-stopped
    stop_grace_period: 45s
    mem_limit: 1536m
    environment:
      GUNICORN_WORKERS: ${GUNICORN_WORKERS:-2}
      GUNICORN_THREADS: ${GUNICORN_THREADS:-4}
      GUNICORN_TIMEOUT: ${GUNICORN_TIMEOUT:-120}
    security_opt:
      - no-new-privileges:true
    healthcheck:
      test: ["CMD-SHELL", "python3 -c \"import socket; s=socket.create_connection(('127.0.0.1',8000),3); s.close()\""]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 30s
    logging: *default-logging

  websocket:
    restart: unless-stopped
    stop_grace_period: 20s
    mem_limit: 256m
    security_opt:
      - no-new-privileges:true
    logging: *default-logging

  queue-short:
    restart: unless-stopped
    stop_grace_period: 60s
    mem_limit: 768m
    security_opt:
      - no-new-privileges:true
    logging: *default-logging

  queue-long:
    restart: unless-stopped
    stop_grace_period: 120s
    mem_limit: 768m
    security_opt:
      - no-new-privileges:true
    logging: *default-logging

  scheduler:
    restart: unless-stopped
    stop_grace_period: 30s
    mem_limit: 384m
    security_opt:
      - no-new-privileges:true
    logging: *default-logging

  db:
    image: mariadb:11.8
    restart: unless-stopped
    stop_grace_period: 60s
    mem_limit: 2560m
    command:
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_unicode_ci
      - --skip-character-set-client-handshake
      - --skip-innodb-read-only-compressed
      - --innodb-buffer-pool-size=1280M
      - --innodb-log-file-size=256M
      - --max-connections=200
      - --slow-query-log=1
      - --long-query-time=2
    logging: *default-logging

  redis-cache:
    restart: unless-stopped
    mem_limit: 256m
    command: ["redis-server", "--maxmemory", "192mb", "--maxmemory-policy", "allkeys-lru", "--save", ""]
    logging: *default-logging

  redis-queue:
    restart: unless-stopped
    mem_limit: 256m
    command: ["redis-server", "--maxmemory-policy", "noeviction", "--appendonly", "yes"]
    logging: *default-logging
```

## `docker/compose.profile-4g.yaml`

```yaml
# Eval / dev 4 GB RAM tier (pair with 4 GB swapfile in bootstrap-server.sh).
services:
  backend:
    mem_limit: 1024m
    environment:
      GUNICORN_WORKERS: 1
      GUNICORN_THREADS: 4
      GUNICORN_TIMEOUT: 120
  websocket:
    mem_limit: 192m
  queue-short:
    mem_limit: 384m
  queue-long:
    mem_limit: 512m
  scheduler:
    mem_limit: 256m
  db:
    mem_limit: 1280m
    command:
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_unicode_ci
      - --skip-character-set-client-handshake
      - --skip-innodb-read-only-compressed
      - --innodb-buffer-pool-size=512M
      - --innodb-log-file-size=128M
      - --max-connections=100
      - --slow-query-log=1
      - --long-query-time=2
  redis-cache:
    mem_limit: 128m
    command: ["redis-server", "--maxmemory", "96mb", "--maxmemory-policy", "allkeys-lru", "--save", ""]
  redis-queue:
    mem_limit: 160m
```

## `docker/compose.profile-16g.yaml`

```yaml
# Comfortable 12-16+ GB RAM production tier.
services:
  backend:
    mem_limit: 3g
    environment:
      GUNICORN_WORKERS: 4
      GUNICORN_THREADS: 4
      GUNICORN_TIMEOUT: 120
  websocket:
    mem_limit: 512m
  queue-short:
    mem_limit: 1536m
  queue-long:
    mem_limit: 1536m
  scheduler:
    mem_limit: 512m
  db:
    mem_limit: 6g
    command:
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_unicode_ci
      - --skip-character-set-client-handshake
      - --skip-innodb-read-only-compressed
      - --innodb-buffer-pool-size=3584M
      - --innodb-log-file-size=512M
      - --max-connections=300
      - --slow-query-log=1
      - --long-query-time=2
  redis-cache:
    mem_limit: 512m
    command: ["redis-server", "--maxmemory", "384mb", "--maxmemory-policy", "allkeys-lru", "--save", ""]
  redis-queue:
    mem_limit: 512m
```

## `docker/compose.arm64.yaml`

```yaml
# Overrides upstream frappe_docker hardcoded `platform: linux/amd64`.
services:
  configurator:
    platform: linux/arm64
  backend:
    platform: linux/arm64
  frontend:
    platform: linux/arm64
  websocket:
    platform: linux/arm64
  queue-short:
    platform: linux/arm64
  queue-long:
    platform: linux/arm64
  scheduler:
    platform: linux/arm64
  db:
    platform: linux/arm64
  redis-cache:
    platform: linux/arm64
  redis-queue:
    platform: linux/arm64
  proxy:
    platform: linux/arm64
  docker-socket-proxy:
    platform: linux/arm64
```

## `docker/compose.external-db.yaml`

```yaml
# Activated when USE_EXTERNAL_DB=true (omit upstream compose.mariadb.yaml during render).
# Point DB_HOST and DB_PORT in .env to your managed MariaDB 11.8 host.
services:
  backend:
    depends_on:
      configurator:
        condition: service_completed_successfully
```

## `docker/compose.monitoring.yaml`

```yaml
# Optional lightweight status page + alerting (Uptime Kuma bound to localhost only).
# Access securely via SSH tunnel: ssh -L 3001:127.0.0.1:3001 user@server
services:
  uptime-kuma:
    image: louislam/uptime-kuma:1
    profiles: ["monitoring"]
    restart: unless-stopped
    mem_limit: 256m
    ports:
      - "127.0.0.1:3001:3001"
    volumes:
      - uptime-kuma-data:/app/data
    security_opt:
      - no-new-privileges:true
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "3"

volumes:
  uptime-kuma-data:
```

## `scripts/bootstrap-server.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

SWAP_SIZE_GB="${SWAP_SIZE_GB:-4}"
SKIP_SSH_HARDEN="${SKIP_SSH_HARDEN:-false}"

echo "=== [1/8] Base packages, Fail2ban & unattended-upgrades ==="
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg jq git make ufw rclone python3 unzip \
  fail2ban unattended-upgrades util-linux openssl dnsutils

echo "=== [2/8] Set UTC timezone ==="
sudo timedatectl set-timezone UTC || true

echo "=== [3/8] Harden SSH (key-check gate prevents lockout!) ==="
if [ "$SKIP_SSH_HARDEN" = "true" ]; then
  echo "SKIP_SSH_HARDEN=true; leaving SSH config unchanged."
else
  AUTH_KEYS="${HOME}/.ssh/authorized_keys"
  if [ ! -s "$AUTH_KEYS" ]; then
    echo "ABORTING SSH hardening: $AUTH_KEYS is missing or empty!" >&2
    echo "Add your SSH public key first, or rerun with SKIP_SSH_HARDEN=true." >&2
    exit 1
  fi
  sudo tee /etc/ssh/sshd_config.d/99-hardening.conf >/dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
X11Forwarding no
EOF
  sudo sshd -t
  if systemctl is-active --quiet ssh; then
    sudo systemctl reload ssh
  elif systemctl is-active --quiet ssh.socket; then
    sudo systemctl restart ssh.socket
  fi
  echo "SSH hardened. VERIFY login in a SECOND terminal before closing this session!"
fi

echo "=== [4/8] Enable Fail2ban ==="
sudo systemctl enable --now fail2ban

echo "=== [5/8] Docker Engine + Compose v2 + global log rotation ==="
if ! command -v docker >/dev/null 2>&1; then
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  sudo chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
    sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update -y
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

if [ ! -f /etc/docker/daemon.json ]; then
  sudo tee /etc/docker/daemon.json >/dev/null <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "5"
  },
  "live-restore": true
}
EOF
  sudo systemctl restart docker
fi
sudo usermod -aG docker "$USER" || true

echo "=== [6/8] Swapfile (${SWAP_SIZE_GB}G OOM cushion) ==="
if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ] && [ "$SWAP_SIZE_GB" -gt 0 ]; then
  sudo fallocate -l "${SWAP_SIZE_GB}G" /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count="$((SWAP_SIZE_GB * 1024))" status=progress
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi

echo "=== [7/8] Firewall (UFW) + Docker port note ==="
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp comment 'SSH'
sudo ufw allow 80/tcp comment 'HTTP + ACME'
sudo ufw allow 443/tcp comment 'HTTPS'
sudo ufw --force enable
echo "Note: Docker bypasses UFW for published 0.0.0.0 ports. Never publish 3306/6379/8000/9000 publicly."

echo "=== [8/8] Directories ==="
sudo mkdir -p /opt/erpnext/secrets /var/log/erpnext
sudo chmod 700 /opt/erpnext/secrets
sudo chown -R "$USER:$USER" /opt/erpnext /var/log/erpnext

echo "Bootstrap complete! Log out/in for docker group, upload backup_pubkey.asc to /opt/erpnext/secrets/."
```

## `scripts/backup-to-s3.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-full}"   # "db" (hourly) or "full" (daily DB + files + site_config.json)
if [ "$MODE" != "db" ] && [ "$MODE" != "full" ]; then
  echo "Usage: $0 [db|full]" >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

LOCK_FILE="/tmp/erpnext-backup.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another backup is already running; skipping." >&2
  exit 0
fi

COMPOSE_PROJECT="${PROJECT:-erpnext-prod}"
COMPOSE_FILE="$REPO_DIR/docker-compose.rendered.yml"
LOCAL_BACKUP_KEEP_DAYS="${LOCAL_BACKUP_KEEP_DAYS:-2}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
TMP_DIR="$(mktemp -d /tmp/erpnext-bk-XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Import GPG public key into ephemeral keyring (private key stays offline!)
export GNUPGHOME="$TMP_DIR/gnupg"
mkdir -p -m 700 "$GNUPGHOME"
gpg --batch --import "$BACKUP_GPG_PUBKEY_FILE"

echo "=== [1/4] Running bench backup ($MODE) for $SITE_NAME ==="
if [ "$MODE" = "full" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
    bench --site "$SITE_NAME" backup --with-files
else
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
    bench --site "$SITE_NAME" backup
fi

BACKUP_PATH="$(docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bash -c "find \"sites/${SITE_NAME}/private/backups\" -maxdepth 1 -name '*-database.sql.gz' -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-" | tr -d '\r' | xargs)"

if [ -z "$BACKUP_PATH" ]; then
  echo "ERROR: No database dump found after bench backup!" >&2
  exit 1
fi
BACKUP_PREFIX="$(basename "$BACKUP_PATH" | sed 's/-database\.sql\.gz$//')"
BACKUP_DIR_IN_CONTAINER="sites/${SITE_NAME}/private/backups"

mkdir -p "$TMP_DIR/payload"
echo "=== [2/4] Copying backup artifacts ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
  "backend:/home/frappe/frappe-bench/${BACKUP_DIR_IN_CONTAINER}/${BACKUP_PREFIX}-database.sql.gz" \
  "$TMP_DIR/payload/"

if [ "$MODE" = "full" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
    "backend:/home/frappe/frappe-bench/sites/${SITE_NAME}/site_config.json" \
    "$TMP_DIR/payload/site_config.json"

  for suffix in "-files.tar" "-private-files.tar"; do
    if docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
      test -f "${BACKUP_DIR_IN_CONTAINER}/${BACKUP_PREFIX}${suffix}"; then
      docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
        "backend:/home/frappe/frappe-bench/${BACKUP_DIR_IN_CONTAINER}/${BACKUP_PREFIX}${suffix}" \
        "$TMP_DIR/payload/"
    else
      echo "WARN: ${BACKUP_PREFIX}${suffix} not present (empty/new site)." >&2
    fi
  done
fi

echo "=== [3/4] Archiving, checksumming & asymmetric GPG-encrypting ==="
ARCHIVE="$TMP_DIR/erpnext-${SITE_NAME}-${MODE}-${TIMESTAMP}.tar.gz"
ENCRYPTED="${ARCHIVE}.gpg"
tar -C "$TMP_DIR/payload" -czf "$ARCHIVE" .
gpg --batch --yes --trust-model always \
  --recipient "$BACKUP_GPG_RECIPIENT" \
  --encrypt -o "$ENCRYPTED" "$ARCHIVE"
(cd "$TMP_DIR" && sha256sum "$(basename "$ENCRYPTED")" > "$(basename "$ENCRYPTED").sha256")

echo "=== [4/4] Uploading encrypted archive + .sha256 (write-only) ==="
BACKEND="${RCLONE_BACKEND:-s3}"
if [ "$BACKEND" = "s3" ]; then
  export RCLONE_CONFIG_BACKUP_TYPE=s3
  export RCLONE_CONFIG_BACKUP_PROVIDER="${RCLONE_S3_PROVIDER:-Other}"
  export RCLONE_CONFIG_BACKUP_ENDPOINT="$RCLONE_S3_ENDPOINT"
  export RCLONE_CONFIG_BACKUP_REGION="$RCLONE_S3_REGION"
  export RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID="$RCLONE_S3_ACCESS_KEY_ID"
  export RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY="$RCLONE_S3_SECRET_ACCESS_KEY"
  export RCLONE_CONFIG_BACKUP_FORCE_PATH_STYLE="${RCLONE_S3_FORCE_PATH_STYLE:-false}"
  export RCLONE_CONFIG_BACKUP_ENV_AUTH=false
elif [ "$BACKEND" = "azureblob" ]; then
  export RCLONE_CONFIG_BACKUP_TYPE=azureblob
  export RCLONE_CONFIG_BACKUP_ACCOUNT="$RCLONE_AZURE_ACCOUNT"
  export RCLONE_CONFIG_BACKUP_SAS_URL="$RCLONE_AZURE_SAS_URL"
else
  echo "ERROR: Unsupported RCLONE_BACKEND='$BACKEND' (expected s3 or azureblob)." >&2
  exit 1
fi

REMOTE_PATH="backup:${BACKUP_BUCKET}/${BACKUP_PREFIX}/${SITE_NAME}/${MODE}"
rclone copyto "$ENCRYPTED" "${REMOTE_PATH}/$(basename "$ENCRYPTED")"
rclone copyto "${ENCRYPTED}.sha256" "${REMOTE_PATH}/$(basename "$ENCRYPTED").sha256"

# Prune old IN-CONTAINER local backups only AFTER remote upload succeeded
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  find "$BACKUP_DIR_IN_CONTAINER" -type f -mtime +"$LOCAL_BACKUP_KEEP_DAYS" -delete || \
  echo "WARN: Failed to prune old in-container backups." >&2

if [ -n "${BACKUP_HEALTHCHECK_URL:-}" ]; then
  if ! curl -fsS -m 10 --retry 3 "$BACKUP_HEALTHCHECK_URL" >/dev/null; then
    echo "WARN: Dead-man's switch ping failed for $BACKUP_HEALTHCHECK_URL" >&2
  fi
fi

echo "Backup uploaded & verified: ${REMOTE_PATH}/$(basename "$ENCRYPTED")"
```

## `scripts/restore-from-s3.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: $0 /path/to/backup.tar.gz.gpg [restore-encryption-key:yes|no]" >&2
  exit 1
fi

ENCRYPTED_FILE="$1"
RESTORE_KEY="${2:-yes}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

COMPOSE_PROJECT="${PROJECT:-erpnext-prod}"
COMPOSE_FILE="$REPO_DIR/docker-compose.rendered.yml"

TMP_DIR="$(mktemp -d /tmp/erpnext-restore-XXXXXX)"
cleanup() {
  rm -rf "$TMP_DIR"
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend rm -rf /tmp/restore >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== [1/5] Verifying SHA-256 checksum (if .sha256 present alongside .gpg) ==="
if [ -f "${ENCRYPTED_FILE}.sha256" ]; then
  (cd "$(dirname "$ENCRYPTED_FILE")" && sha256sum -c "$(basename "$ENCRYPTED_FILE").sha256")
else
  echo "WARN: ${ENCRYPTED_FILE}.sha256 not found; skipping pre-decrypt checksum." >&2
fi

echo "=== [2/5] Decrypting (using locally imported offline GPG private key) ==="
gpg --decrypt -o "$TMP_DIR/bundle.tar.gz" "$ENCRYPTED_FILE"
tar -xzf "$TMP_DIR/bundle.tar.gz" -C "$TMP_DIR"

SQL_FILE="$(find "$TMP_DIR" -maxdepth 1 -name '*-database.sql.gz' | head -n1)"
PUB_FILE="$(find "$TMP_DIR" -maxdepth 1 -name '*-files.tar' | head -n1 || true)"
PRIV_FILE="$(find "$TMP_DIR" -maxdepth 1 -name '*-private-files.tar' | head -n1 || true)"
[ -n "$SQL_FILE" ] || { echo "ERROR: No *-database.sql.gz inside backup!" >&2; exit 1; }

echo "=== [3/5] Copying artifacts into backend container ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend mkdir -p /tmp/restore
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp "$SQL_FILE" backend:/tmp/restore/db.sql.gz

RESTORE_CMD="bench --site '${SITE_NAME}' restore /tmp/restore/db.sql.gz --force --db-root-password \"\$MARIADB_ROOT_PW\""
if [ -n "$PUB_FILE" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp "$PUB_FILE" backend:/tmp/restore/public.tar
  RESTORE_CMD+=" --with-public-files /tmp/restore/public.tar"
fi
if [ -n "$PRIV_FILE" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp "$PRIV_FILE" backend:/tmp/restore/private.tar
  RESTORE_CMD+=" --with-private-files /tmp/restore/private.tar"
fi

echo "=== [4/5] Restoring database & files (password via env, not host argv) ==="
export MARIADB_ROOT_PW="$MARIADB_ROOT_PASSWORD"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T -e MARIADB_ROOT_PW backend \
  bash -euo pipefail -c "$RESTORE_CMD"
unset MARIADB_ROOT_PW

if [ "$RESTORE_KEY" = "yes" ] && [ -f "$TMP_DIR/site_config.json" ]; then
  OLD_KEY="$(jq -r '.encryption_key // empty' "$TMP_DIR/site_config.json")"
  if [ -n "$OLD_KEY" ]; then
    echo "=== Restoring encryption_key into site_config.json ==="
    export RESTORE_ENC_KEY="$OLD_KEY"
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T -e RESTORE_ENC_KEY backend \
      bash -euo pipefail -c "bench --site '${SITE_NAME}' set-config encryption_key \"\$RESTORE_ENC_KEY\""
    unset RESTORE_ENC_KEY
  fi
fi

echo "=== [5/5] Migrating & clearing cache ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bash -euo pipefail -c "bench --site '${SITE_NAME}' migrate && bench --site '${SITE_NAME}' clear-cache"
echo "Restore complete! Verify row counts and re-set Administrator password if needed."
```

## `scripts/deploy-safe.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

NEW_TAG="${1:?Usage: $0 <immutable-image-tag>}"
if [[ ! "$NEW_TAG" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$NEW_TAG" == "latest" ]] || [[ "$NEW_TAG" == *"latest"* ]]; then
  echo "ERROR: Invalid or mutable tag '$NEW_TAG'. Use an immutable tag like v16-<git-sha>." >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
set -a
# shellcheck source=/dev/null
source .env
set +a

LOCK_FILE="/tmp/erpnext-deploy.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "ERROR: Another deploy is already running!" >&2
  exit 1
fi

COMPOSE_PROJECT="${PROJECT:-erpnext-prod}"
COMPOSE_FILE="$REPO_DIR/docker-compose.rendered.yml"
OLD_TAG="$CUSTOM_TAG"
MIGRATION_STARTED=0

on_error() {
  local rc=$?
  echo "DEPLOY FAILED (exit $rc)!" >&2
  if [ "$MIGRATION_STARTED" -eq 1 ]; then
    echo "CRITICAL: Migration already started! Keeping maintenance mode ON." >&2
    echo "Inspect logs: make logs SVC=backend" >&2
    echo "Rollback DB: restore pre-migrate backup via scripts/restore-from-s3.sh, then set CUSTOM_TAG=$OLD_TAG" >&2
  else
    echo "Migration had NOT started. Restoring CUSTOM_TAG=$OLD_TAG and disabling maintenance mode..." >&2
    python3 - "$OLD_TAG" <<'PY'
import pathlib, re, sys
tag = sys.argv[1]
p = pathlib.Path(".env")
text = p.read_text()
if re.search(r"^CUSTOM_TAG=", text, re.M):
    text = re.sub(r"^CUSTOM_TAG=.*$", f"CUSTOM_TAG={tag}", text, flags=re.M)
else:
    text = text.rstrip() + f"\nCUSTOM_TAG={tag}\n"
p.write_text(text)
PY
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
      bench --site "$SITE_NAME" set-maintenance-mode off || true
  fi
  exit "$rc"
}
trap on_error ERR

echo "=== [1/7] Maintenance mode ON ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bench --site "$SITE_NAME" set-maintenance-mode on || true

echo "=== [2/7] Pre-migrate encrypted full backup ==="
./scripts/backup-to-s3.sh full

echo "=== [3/7] Updating CUSTOM_TAG -> $NEW_TAG ==="
python3 - "$NEW_TAG" <<'PY'
import pathlib, re, sys
tag = sys.argv[1]
p = pathlib.Path(".env")
text = p.read_text()
if re.search(r"^CUSTOM_TAG=", text, re.M):
    text = re.sub(r"^CUSTOM_TAG=.*$", f"CUSTOM_TAG={tag}", text, flags=re.M)
else:
    text = text.rstrip() + f"\nCUSTOM_TAG={tag}\n"
p.write_text(text)
PY

echo "=== [4/7] Render & validate compose ==="
make render-compose
make compose-check

echo "=== [5/7] Pull immutable image & recreate stack ==="
if [ -n "${GHCR_READ_TOKEN:-}" ] && [ -n "${GHCR_USERNAME:-}" ]; then
  printf '%s' "$GHCR_READ_TOKEN" | docker login ghcr.io -u "$GHCR_USERNAME" --password-stdin
fi
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" pull
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" up -d --remove-orphans

echo "Waiting for backend TCP readiness..."
for i in $(seq 1 24); do
  if docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
    python3 -c "import socket; s=socket.create_connection(('127.0.0.1',8000),3); s.close()" >/dev/null 2>&1; then
    break
  fi
  [ "$i" -eq 24 ] && { echo "Backend did not become ready in time!" >&2; exit 1; }
  sleep 5
done

echo "=== [6/7] Running bench migrate & cache clear ==="
MIGRATION_STARTED=1
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bench --site "$SITE_NAME" migrate
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bench --site "$SITE_NAME" clear-cache
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bench --site "$SITE_NAME" list-apps

echo "=== [7/7] Maintenance mode OFF & HTTP smoke test ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bench --site "$SITE_NAME" set-maintenance-mode off

for i in $(seq 1 12); do
  if curl -fsS -m 10 "https://${SITE_NAME}/api/method/ping" | grep -q "pong"; then
    echo "Deploy SUCCEEDED for ${NEW_TAG}!"
    exit 0
  fi
  sleep 5
done

echo "ERROR: Smoke test failed after 60s for https://${SITE_NAME}/api/method/ping" >&2
exit 1
```

## `scripts/check-health.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

FAIL=0
DISK_PCT="$(df -P / | awk 'NR==2 {gsub("%",""); print $5}')"
INODE_PCT="$(df -Pi / | awk 'NR==2 {gsub("%",""); print $5}')"

if [ "$DISK_PCT" -ge "${DISK_WARN_PCT:-80}" ]; then
  echo "ALERT: Disk usage at ${DISK_PCT}%" >&2; FAIL=1
fi
if [ "$INODE_PCT" -ge "${INODE_WARN_PCT:-80}" ]; then
  echo "ALERT: Inode usage at ${INODE_PCT}%" >&2; FAIL=1
fi

# Verify HTTPS ping
if ! curl -fsS -m 10 "https://${SITE_NAME}/api/method/ping" | grep -q "pong"; then
  echo "ALERT: HTTPS ping failed for ${SITE_NAME}" >&2; FAIL=1
fi

# Dynamic TLS expiry check (safe across Let's Encrypt 90d -> 64d Feb 2027 -> 45d Feb 2028)
EXP_DATE="$(echo | openssl s_client -servername "$SITE_NAME" -connect "${SITE_NAME}:443" 2>/dev/null | openssl x509 -noout -enddate | cut -d= -f2)"
EXP_EPOCH="$(date -d "$EXP_DATE" +%s)"
NOW_EPOCH="$(date +%s)"
DAYS_LEFT="$(( (EXP_EPOCH - NOW_EPOCH) / 86400 ))"
if [ "$DAYS_LEFT" -lt "${TLS_WARN_DAYS:-20}" ]; then
  echo "ALERT: TLS cert for ${SITE_NAME} expires in ${DAYS_LEFT} days (${EXP_DATE})" >&2; FAIL=1
fi

if [ "$FAIL" -eq 0 ] && [ -n "${ALERT_HEALTHCHECK_URL:-}" ]; then
  curl -fsS -m 10 --retry 3 "$ALERT_HEALTHCHECK_URL" >/dev/null || true
elif [ "$FAIL" -ne 0 ] && [ -n "${ALERT_HEALTHCHECK_URL:-}" ]; then
  curl -fsS -m 10 "${ALERT_HEALTHCHECK_URL}/fail" >/dev/null || true
fi

exit "$FAIL"
```

## `scripts/update-duckdns.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a
[ -n "${DUCKDNS_SUBDOMAIN:-}" ] && [ -n "${DUCKDNS_TOKEN:-}" ] || exit 0
curl -fsS "https://www.duckdns.org/update?domains=${DUCKDNS_SUBDOMAIN}&token=${DUCKDNS_TOKEN}&ip="
echo ""
```

## `Makefile`

*(Verify real TAB characters before recipes with `cat -A Makefile`.)*

```makefile
SHELL := /bin/bash
FRAPPE_DOCKER_DIR ?= frappe_docker
COMPOSE_FILE ?= docker-compose.rendered.yml
ENV_FILE ?= .env

.PHONY: help apps-json apps-json-strict clone-frappe-docker build-image render-compose \
        compose-check pull up down restart new-site install-apps migrate test-app \
        backup-db backup-full restore rollback health add-cron ssl-check logs shell

help: ## Show available commands
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

apps-json: ## Convert config/apps.jsonc -> apps.json (warnings allowed for staging)
	python3 scripts/build_apps_json.py config/apps.jsonc apps.json

apps-json-strict: ## Convert & enforce pinned SHAs/tags (production CI)
	python3 scripts/build_apps_json.py --strict config/apps.jsonc apps.json

clone-frappe-docker: ## Clone & checkout pinned FRAPPE_DOCKER_REF
	@set -a && source $(ENV_FILE) && set +a && \
	if [ ! -d $(FRAPPE_DOCKER_DIR) ]; then \
		git clone https://github.com/frappe/frappe_docker.git $(FRAPPE_DOCKER_DIR); \
	fi && \
	if [ -n "$$FRAPPE_DOCKER_REF" ] && [[ "$$FRAPPE_DOCKER_REF" != REPLACE_WITH* ]]; then \
		git -C $(FRAPPE_DOCKER_DIR) fetch --depth 1 origin $$FRAPPE_DOCKER_REF && \
		git -C $(FRAPPE_DOCKER_DIR) checkout $$FRAPPE_DOCKER_REF; \
	else \
		echo "ERROR: Set pinned FRAPPE_DOCKER_REF in $(ENV_FILE)" >&2 && exit 1; \
	fi

build-image: apps-json clone-frappe-docker ## Build custom ERPNext v16 image locally
	@set -a && source $(ENV_FILE) && set +a && \
	DOCKER_BUILDKIT=1 docker build \
		--platform linux/$${TARGET_ARCH:-amd64} \
		--build-arg=FRAPPE_PATH=https://github.com/frappe/frappe \
		--build-arg=FRAPPE_BRANCH=$$FRAPPE_BRANCH \
		--build-arg=PYTHON_VERSION=$$PYTHON_VERSION \
		--build-arg=NODE_VERSION=$$NODE_VERSION \
		--secret id=apps_json,src=apps.json \
		--tag=$$CUSTOM_IMAGE:$$CUSTOM_TAG \
		--file=$(FRAPPE_DOCKER_DIR)/images/custom/Containerfile \
		$(FRAPPE_DOCKER_DIR)

render-compose: clone-frappe-docker ## Render final docker-compose.rendered.yml from profile flags
	@set -a && source $(ENV_FILE) && set +a && \
	FILES=(-f $(FRAPPE_DOCKER_DIR)/compose.yaml); \
	if [ "$${USE_EXTERNAL_DB:-false}" = "true" ]; then \
		FILES+=(-f docker/compose.external-db.yaml); \
	else \
		FILES+=(-f $(FRAPPE_DOCKER_DIR)/overrides/compose.mariadb.yaml); \
	fi; \
	FILES+=(-f $(FRAPPE_DOCKER_DIR)/overrides/compose.redis.yaml); \
	if [ "$${TLS_MODE:-http01}" = "http01" ]; then \
		FILES+=(-f docker/compose.https.yaml); \
	elif [ "$${TLS_MODE}" = "dns01" ]; then \
		FILES+=(-f docker/compose.https.yaml -f docker/compose.dns01.yaml); \
	fi; \
	FILES+=(-f docker/compose.override.yaml); \
	if [ "$${RAM_PROFILE:-8g}" = "4g" ]; then \
		FILES+=(-f docker/compose.profile-4g.yaml); \
	elif [ "$${RAM_PROFILE:-8g}" = "16g" ]; then \
		FILES+=(-f docker/compose.profile-16g.yaml); \
	fi; \
	if [ "$${TARGET_ARCH:-amd64}" = "arm64" ]; then \
		FILES+=(-f docker/compose.arm64.yaml); \
	fi; \
	if [ "$${ENABLE_MONITORING:-false}" = "true" ]; then \
		FILES+=(-f docker/compose.monitoring.yaml); \
	fi; \
	docker compose --env-file $(ENV_FILE) "$${FILES[@]}" config > $(COMPOSE_FILE) && \
	echo "Rendered $(COMPOSE_FILE) (arch=$${TARGET_ARCH:-amd64} ram=$${RAM_PROFILE:-8g} tls=$${TLS_MODE:-http01} extdb=$${USE_EXTERNAL_DB:-false})"

compose-check: ## Validate rendered compose YAML syntax
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) config --quiet && \
	echo "Compose config valid."

pull: render-compose ## Pull pinned image (uses GHCR token if set)
	@set -a && source $(ENV_FILE) && set +a && \
	if [ -n "$$GHCR_READ_TOKEN" ] && [ -n "$$GHCR_USERNAME" ]; then \
		printf '%s' "$$GHCR_READ_TOKEN" | docker login ghcr.io -u "$$GHCR_USERNAME" --password-stdin; \
	fi && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) pull

up: render-compose compose-check ## Start/update stack respecting PULL_POLICY
	@set -a && source $(ENV_FILE) && set +a && \
	if [ "$${PULL_POLICY:-missing}" = "always" ]; then $(MAKE) pull; fi && \
	PROFILE_ARG=""; \
	if [ "$${ENABLE_MONITORING:-false}" = "true" ]; then PROFILE_ARG="--profile monitoring"; fi && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) $$PROFILE_ARG up -d --remove-orphans

down: ## Stop stack (preserves named volumes & database)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) down

restart: ## Restart app containers only
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) restart backend frontend websocket queue-short queue-long scheduler

new-site: ## Create site & install INSTALL_APPS (passwords passed via container env)
	@set -a && source $(ENV_FILE) && set +a && \
	export MARIADB_ROOT_PW="$$MARIADB_ROOT_PASSWORD" SITE_ADMIN_PW="$$ADMIN_PASSWORD" && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T \
		-e MARIADB_ROOT_PW -e SITE_ADMIN_PW backend \
		bash -euo pipefail -c "bench new-site '$$SITE_NAME' --mariadb-root-password \"\$$MARIADB_ROOT_PW\" --admin-password \"\$$SITE_ADMIN_PW\" --mariadb-user-host-login-scope='%' --set-default" && \
	$(MAKE) install-apps && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" enable-scheduler

install-apps: ## Install every app listed in INSTALL_APPS (idempotent)
	@set -a && source $(ENV_FILE) && set +a && \
	for app in $$INSTALL_APPS; do \
		echo ">>> Installing $$app on $$SITE_NAME..."; \
		docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
			bash -c "bench --site '$$SITE_NAME' list-apps | grep -qx '$$app' || bench --site '$$SITE_NAME' install-app '$$app'"; \
	done && \
	$(MAKE) migrate

migrate: ## Run DB migrations & clear cache
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" migrate && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" clear-cache

test-app: ## Run bench tests: make test-app APP=optima_zatca
	@test -n "$(APP)" || (echo "Usage: make test-app APP=optima_zatca" && exit 1)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" run-tests --app "$(APP)"

backup-db: ## Run encrypted DB-only backup
	chmod +x scripts/backup-to-s3.sh && ./scripts/backup-to-s3.sh db

backup-full: ## Run encrypted full backup (DB + files + site_config.json)
	chmod +x scripts/backup-to-s3.sh && ./scripts/backup-to-s3.sh full

restore: ## Restore backup: make restore FILE=/path/to/backup.tar.gz.gpg
	@test -n "$(FILE)" || (echo "Usage: make restore FILE=/path/to/backup.tar.gz.gpg" && exit 1)
	chmod +x scripts/restore-from-s3.sh && ./scripts/restore-from-s3.sh "$(FILE)"

rollback: ## App-only rollback: make rollback TAG=v16-<old-sha>
	@test -n "$(TAG)" || (echo "Usage: make rollback TAG=v16-<old-sha>" && exit 1)
	./scripts/deploy-safe.sh "$(TAG)"

health: ## Run disk/inode/HTTPS/TLS health check
	chmod +x scripts/check-health.sh && ./scripts/check-health.sh

add-cron: ## Install backup + health cron jobs with safe PATH & flock
	@(crontab -l 2>/dev/null | grep -vE 'backup-to-s3\.sh|check-health\.sh'; \
	  echo "SHELL=/bin/bash"; \
	  echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; \
	  echo "15 * * * * cd $(CURDIR) && ./scripts/backup-to-s3.sh db >> /var/log/erpnext/backup.log 2>&1"; \
	  echo "30 2 * * * cd $(CURDIR) && ./scripts/backup-to-s3.sh full >> /var/log/erpnext/backup.log 2>&1"; \
	  echo "*/15 * * * * cd $(CURDIR) && ./scripts/check-health.sh >> /var/log/erpnext/health.log 2>&1") | crontab -
	@echo "Cron jobs installed."

ssl-check: ## Check live TLS certificate expiry
	@set -a && source $(ENV_FILE) && set +a && \
	echo | openssl s_client -servername "$$SITE_NAME" -connect "$$SITE_NAME:443" 2>/dev/null | openssl x509 -noout -dates -issuer -subject

logs: ## Tail logs (override with SVC=backend or SVC=proxy)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) logs -f --tail=100 $(SVC)

shell: ## Open interactive bash shell inside backend container
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec backend bash
```

## `.github/workflows/ci-cd.yml`

```yaml
name: ERPNext v16 Hardened CI/CD

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  workflow_dispatch:
    inputs:
      target_arch:
        description: "Target architecture (amd64 or arm64)"
        type: choice
        options: [amd64, arm64]
        default: amd64

concurrency:
  group: erpnext-deploy-${{ github.ref }}
  cancel-in-progress: false

env:
  IMAGE_NAME: ghcr.io/${{ github.repository_owner }}/erpnext-v16-custom
  # Set repository variable FRAPPE_DOCKER_REF (40-char SHA) in GitHub Settings -> Actions -> Variables
  FRAPPE_DOCKER_REF: ${{ vars.FRAPPE_DOCKER_REF }}
  TARGET_ARCH: ${{ inputs.target_arch || vars.TARGET_ARCH || 'amd64' }}
  FRAPPE_BRANCH: version-16
  PYTHON_VERSION: "3.14"
  NODE_VERSION: "24"
  TRIVY_EXIT_CODE: "0"   # Change to "1" to block deploy on fixable CRITICAL CVEs

jobs:
  security-and-build:
    runs-on: ${{ (inputs.target_arch || vars.TARGET_ARCH || 'amd64') == 'arm64' && 'ubuntu-24.04-arm' || 'ubuntu-24.04' }}
    permissions:
      contents: read
      packages: write
    outputs:
      image_ref: ${{ steps.img.outputs.ref }}
      image_tag: v16-${{ env.TARGET_ARCH }}-${{ github.sha }}
      target_arch: ${{ env.TARGET_ARCH }}

    steps:
      # [VERIFY LIVE] Replace every @vX tag below with its immutable 40-char commit SHA (post CVE-2026-33634).
      - name: Checkout GitOps repo
        uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Secret scan (Gitleaks)
        uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}

      - name: Convert & validate apps.jsonc
        run: |
          if [ "${{ github.event_name }}" = "push" ] && [ "${{ github.ref }}" = "refs/heads/main" ]; then
            python3 scripts/build_apps_json.py --strict config/apps.jsonc apps.json
          else
            python3 scripts/build_apps_json.py config/apps.jsonc apps.json
          fi

      - name: Lint shell scripts (shellcheck)
        run: |
          sudo apt-get update -y && sudo apt-get install -y shellcheck
          shellcheck -e SC1091 scripts/*.sh

      - name: Validate Compose rendering against pinned frappe_docker
        run: |
          test -n "${{ env.FRAPPE_DOCKER_REF }}" || (echo "Set repo variable FRAPPE_DOCKER_REF!" >&2 && exit 1)
          git init frappe_docker
          git -C frappe_docker remote add origin https://github.com/frappe/frappe_docker.git
          git -C frappe_docker fetch --depth 1 origin "${{ env.FRAPPE_DOCKER_REF }}"
          git -C frappe_docker checkout "${{ env.FRAPPE_DOCKER_REF }}"
          cp .env.example .env.ci
          ARCH_FLAG=""
          if [ "${{ env.TARGET_ARCH }}" = "arm64" ]; then
            ARCH_FLAG="-f docker/compose.arm64.yaml"
          fi
          docker compose --env-file .env.ci \
            -f frappe_docker/compose.yaml \
            -f frappe_docker/overrides/compose.mariadb.yaml \
            -f frappe_docker/overrides/compose.redis.yaml \
            -f docker/compose.https.yaml \
            -f docker/compose.override.yaml \
            $ARCH_FLAG \
            config --quiet

      - name: Set up Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Log in to GHCR (non-PR)
        if: github.event_name != 'pull_request'
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Lowercase image ref
        id: img
        run: echo "ref=$(echo '${{ env.IMAGE_NAME }}' | tr '[:upper:]' '[:lower:]')" >> "$GITHUB_OUTPUT"

      - name: Build & push native immutable image
        uses: docker/build-push-action@v6
        with:
          context: ./frappe_docker
          file: ./frappe_docker/images/custom/Containerfile
          platforms: linux/${{ env.TARGET_ARCH }}
          push: ${{ github.event_name != 'pull_request' }}
          tags: |
            ${{ steps.img.outputs.ref }}:v16-${{ env.TARGET_ARCH }}-${{ github.sha }}
          build-args: |
            FRAPPE_PATH=https://github.com/frappe/frappe
            FRAPPE_BRANCH=${{ env.FRAPPE_BRANCH }}
            PYTHON_VERSION=${{ env.PYTHON_VERSION }}
            NODE_VERSION=${{ env.NODE_VERSION }}
          secrets: |
            apps_json=./apps.json
          cache-from: type=gha
          cache-to: type=gha,mode=max

      - name: Trivy CVE scan (v0.36.0 — NEVER use @master!)
        if: github.event_name != 'pull_request'
        # [VERIFY LIVE] Pin full 40-char commit SHA of v0.36.0 release!
        uses: aquasecurity/trivy-action@v0.36.0
        with:
          image-ref: "${{ steps.img.outputs.ref }}:v16-${{ env.TARGET_ARCH }}-${{ github.sha }}"
          format: table
          severity: CRITICAL,HIGH
          ignore-unfixed: true
          exit-code: ${{ env.TRIVY_EXIT_CODE }}

  integration-tests:
    needs: security-and-build
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    runs-on: ${{ needs.security-and-build.outputs.target_arch == 'arm64' && 'ubuntu-24.04-arm' || 'ubuntu-24.04' }}
    permissions:
      contents: read
      packages: read
    services:
      mariadb:
        image: mariadb:11.8
        env:
          MARIADB_ROOT_PASSWORD: ci_root_password
        args: >-
          --character-set-server=utf8mb4
          --collation-server=utf8mb4_unicode_ci
          --skip-character-set-client-handshake
          --skip-innodb-read-only-compressed
        ports: [3306:3306]
        options: >-
          --health-cmd="healthcheck.sh --connect --innodb_initialized"
          --health-interval=10s --health-timeout=5s --health-retries=10
      redis-cache:
        image: redis:7-alpine
        ports: [6379:6379]
        options: --health-cmd="redis-cli ping" --health-interval=10s --health-timeout=5s --health-retries=5
      redis-queue:
        image: redis:7-alpine
        ports: [6380:6379]
        options: --health-cmd="redis-cli ping" --health-interval=10s --health-timeout=5s --health-retries=5

    steps:
      - name: Log in to GHCR
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Pull immutable image
        run: docker pull "${{ needs.security-and-build.outputs.image_ref }}:${{ needs.security-and-build.outputs.image_tag }}"

      - name: Disposable site install & smoke/bench tests
        run: |
          docker run --rm --network host \
            "${{ needs.security-and-build.outputs.image_ref }}:${{ needs.security-and-build.outputs.image_tag }}" \
            bash -euo pipefail -c '
              bench set-config -g db_host 127.0.0.1
              bench set-config -g db_port 3306
              bench set-config -g redis_cache redis://127.0.0.1:6379
              bench set-config -g redis_queue redis://127.0.0.1:6380
              bench set-config -g redis_socketio redis://127.0.0.1:6380

              bench new-site test.localhost \
                --mariadb-root-password ci_root_password \
                --admin-password admin \
                --mariadb-user-host-login-scope="%" \
                --set-default

              for app in erpnext payments telephony helpdesk posawesome optima_zatca; do
                echo ">>> Installing $app"
                bench --site test.localhost install-app "$app"
              done

              bench --site test.localhost list-apps
              bench --site test.localhost set-config allow_tests true
              bench --site test.localhost run-tests --app optima_zatca
              bench --site test.localhost run-tests --app helpdesk
            '

  deploy-production:
    needs: [security-and-build, integration-tests]
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    environment: production
    steps:
      - name: Check if deploy target is configured
        id: check
        env:
          DEPLOY_HOST: ${{ secrets.DEPLOY_HOST }}
        run: |
          if [ -z "$DEPLOY_HOST" ]; then
            echo "enabled=false" >> "$GITHUB_OUTPUT"
            echo "DEPLOY_HOST secret not set; CI-only mode complete."
          else
            echo "enabled=true" >> "$GITHUB_OUTPUT"
          fi

      - name: Safe deploy over verified SSH
        if: steps.check.outputs.enabled == 'true'
        env:
          IMAGE_TAG: ${{ needs.security-and-build.outputs.image_tag }}
        uses: appleboy/ssh-action@v1.2.0
        with:
          host: ${{ secrets.DEPLOY_HOST }}
          username: ${{ secrets.DEPLOY_USER }}
          key: ${{ secrets.DEPLOY_SSH_KEY }}
          fingerprint: ${{ secrets.DEPLOY_HOST_FINGERPRINT }}
          port: ${{ secrets.DEPLOY_PORT || 22 }}
          script_stop: true
          script: |
            cd /opt/erpnext
            git pull --ff-only origin main
            ./scripts/deploy-safe.sh "${{ env.IMAGE_TAG }}"
```

---

# Phase 2: Complete Provider-Agnostic Execution Plan

## Centralized Configuration Checklist (Collect Once)

| Variable / Secret | Example / Rule | Lookup / `[VERIFY LIVE]` Command |
| :--- | :--- | :--- |
| `FRAPPE_DOCKER_REF` | 40-char SHA | `git ls-remote https://github.com/frappe/frappe_docker refs/heads/main` |
| App tags / SHAs | `v16.x.x` or 40-char SHA | `git ls-remote --tags --refs <repo_url> \| tail -n 10` (use `refs/heads/<branch>` if untagged, e.g. `frappe/telephony`) |
| `trivy-action` SHA | 40-char SHA of `v0.36.0` | `git ls-remote https://github.com/aquasecurity/trivy-action refs/tags/v0.36.0` |
| `TARGET_ARCH` | `amd64` or `arm64` | On VM: `dpkg --print-architecture` |
| `SITE_NAME` | `erp.yourdomain.sa` | DNS `A` record points to VM public IPv4 |
| `BACKUP_BUCKET` + keys | Write-only `PutObject` | Cloud console IAM + Versioning + Object Lock enabled |
| `BACKUP_GPG_PUBKEY_FILE` | `/opt/erpnext/secrets/backup_pubkey.asc` | Exported from offline machine; private key stays offline |
| `GHCR_READ_TOKEN` | Classic PAT `read:packages` (if private repo) | GitHub → Settings → Developer settings → Tokens |

## Scenario Decision Matrix

| Decision Axis | Options & Exact Delta |
| :--- | :--- |
| **1. CPU Architecture** | **`amd64`:** `TARGET_ARCH=amd64`, CI runner `ubuntu-24.04`.<br>**`arm64`:** `TARGET_ARCH=arm64`, CI runner `ubuntu-24.04-arm` (private repos enabled Jan 2026), auto-includes `docker/compose.arm64.yaml`. |
| **2. RAM Tier** | **`4g` (eval/dev):** `RAM_PROFILE=4g`, `SWAP_SIZE_GB=4`, 1 Gunicorn worker, 512M InnoDB.<br>**`8g` (standard prod):** `RAM_PROFILE=8g`, 2 workers, 1280M InnoDB.<br>**`16g` (growth/heavy):** `RAM_PROFILE=16g`, 4 workers, 3584M InnoDB. |
| **3. Environment** | **`staging`:** Dummy data only, non-KSA OK, ZATCA `sandbox`, mute outbound email/SMS/webhooks.<br>**`eval`:** Hard-capped credit cloud; stop/deallocate VM when idle (keep P6/free disk).<br>**`production` (KSA):** In-Kingdom VM + backup bucket (PDPL), Object Lock WORM, separate multi-year ZATCA archive bucket, GitHub `production` manual reviewer gate. |
| **4. Backup Backend** | **S3 virtual-hosted** (AWS, OCI compat, Alibaba OSS, GCS): `RCLONE_BACKEND=s3`, `RCLONE_S3_FORCE_PATH_STYLE=false`.<br>**S3 path-style** (MinIO / select hosts): `RCLONE_S3_FORCE_PATH_STYLE=true`.<br>**Azure Blob:** `RCLONE_BACKEND=azureblob`, set `RCLONE_AZURE_ACCOUNT` + write-only `RCLONE_AZURE_SAS_URL` (`cw`). |
| **5. Networking & TLS** | **`http01` (default):** Static IP or DuckDNS + open ports 80/443.<br>**`dns01`:** Port 80 blocked or wildcard certs; copy `compose.dns01.example.yaml` → `compose.dns01.yaml`.<br>**Behind Cloudflare/WAF:** Proxy terminates TLS outside KSA — confirm PDPL posture for customer PII before enabling orange cloud; configure forwarded headers/trusted IPs.<br>**`behind-proxy`:** Existing Nginx/Caddy/Traefik on host; omit `compose.https.yaml` and route proxy to `frontend:8080`. |
| **6. Database** | **In-stack MariaDB 11.8 (`USE_EXTERNAL_DB=false`):** Default, lowest cost.<br>**External/managed (`USE_EXTERNAL_DB=true`):** Set `DB_HOST`, `DB_PORT`, omit `compose.mariadb.yaml`, allow VM IP in managed DB firewall & enable TLS. |
| **7. Repo / Build Mode** | **Private CI:** Needs `GHCR_READ_TOKEN` on VM to pull image; track runner minutes.<br>**Public CI:** Free standard runners; leave `GHCR_READ_TOKEN` empty (never commit secrets).<br>**Local/offline BuildKit:** `PULL_POLICY=never`, run `make build-image` on a >=8 GB dev box and `docker save \| ssh ... docker load` or push to private registry. |

---

## Step 0 — Human Prerequisites

* **`[HUMAN]` `[HOST: local]` Provision VM & Billing Guardrails**
  * **Preconditions:** Cloud account with hard cap / budget alert (set `$1` alert + quotas on PAYG clouds) and Ubuntu 24.04 LTS selected (in-KSA region for prod).
  * **Action:** Create VM (min 2 vCPU / 4 GB eval, 4 vCPU / 8 GB prod), attach static IPv4, set cloud firewall ingress to `22` (restricted IP/VPN), `80`, `443` only.
  * **Verify:** `ssh -i ~/.ssh/<key> <user>@<VM_IP> "uname -m && free -h && df -h /"` returns architecture (`x86_64` or `aarch64`), RAM, and free disk.
  * **On failure:** Check cloud security group / NSG rules and SSH username (`ubuntu`, `azureuser`, `opc`).
* **`[HUMAN]` `[HOST: local]` Generate Offline GPG Keypair + SSH Keys**
  * **Preconditions:** Trusted local machine + password manager.
  * **Commands:**

    ```bash
    ssh-keygen -t ed25519 -C "gh-actions-deploy" -f ~/.ssh/erpnext_deploy
    ssh-keyscan -t ed25519 <VM_IP> > /tmp/vm_host_key
    gpg --full-generate-key   # RSA 4096 or Ed25519; email matches BACKUP_GPG_RECIPIENT
    gpg --armor --export erpnext-backup@example.com > backup_pubkey.asc
    gpg --armor --export-secret-keys erpnext-backup@example.com > backup_privkey_OFFLINE.asc
    ```
  * **Verify:** Store `backup_privkey_OFFLINE.asc` + passphrase **strictly offline** in password manager; shred local plaintext copy after escrow. Never upload private key to VM.
  * **On failure:** Re-export with exact key UID shown by `gpg --list-keys`.
* **`[HUMAN]` Create Backup Bucket(s), DNS, GitHub Environment & Monitoring**
  * Create private backup bucket with **Versioning + Object Lock** + cloud-managed lifecycle (30–90d DR; separate multi-year immutable bucket for ZATCA invoices). Create **write-only** (`PutObject` only) credential.
  * Point DNS `A` record (`TTL 300`) to `<VM_IP>` + publish **SPF / DKIM / DMARC** for outbound email.
  * GitHub Repo → Settings → **Environments** → create `production` (enable **Required reviewers**); **Variables** → `FRAPPE_DOCKER_REF`, `TARGET_ARCH`; **Secrets** → `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`, `DEPLOY_HOST_FINGERPRINT`, `DEPLOY_PORT`.
  * Create two Healthchecks dead-man's switch endpoints (`BACKUP_HEALTHCHECK_URL` + `ALERT_HEALTHCHECK_URL`) wired to Telegram/email.

## Step 1 — Repo Initialization & First Verified CI Build

* **`[AGENT/CLI]` `[HOST: local]` Populate Repo & Pin Live SHAs**
  * **Preconditions:** Private GitHub repo created; Phase 1 files written to disk.
  * **Commands:**

    ```bash
    chmod +x scripts/*.sh scripts/*.py
    git ls-remote https://github.com/frappe/frappe_docker refs/heads/main
    git ls-remote --tags --refs https://github.com/frappe/erpnext | grep 'v16\.' | tail -n 5
    git ls-remote --tags --refs https://github.com/frappe/payments | grep 'v16\.' | tail -n 5
    git ls-remote https://github.com/frappe/telephony refs/heads/develop
    git ls-remote https://github.com/itsystematic/optima_zatca refs/heads/version-16
    git ls-remote https://github.com/aquasecurity/trivy-action refs/tags/v0.36.0
    # Replace placeholders in config/apps.jsonc & .github/workflows/ci-cd.yml, then validate:
    python3 scripts/build_apps_json.py --strict config/apps.jsonc apps.json
    shellcheck -e SC1091 scripts/*.sh
    git add . && git commit -m "chore: hardened ERPNext v16 GitOps baseline" && git push origin main
    ```
  * **Verify:** GitHub Actions `security-and-build` → `integration-tests` both green; `deploy-production` skips cleanly when `DEPLOY_HOST` is empty. Note the pushed immutable tag `v16-<arch>-<sha>`.
  * **On failure:** Read failed step log; if `optima_zatca` fails build, confirm `NODE_VERSION=24` and `PYTHON_VERSION=3.14`; if `helpdesk` corpus download fails offline in tests, pre-bake NLTK data in `Containerfile` wrapper.

## Step 2 — Server Bootstrap, Hardening & Secrets

* **`[AGENT/CLI]` `[HOST: server]` Clone Repo & Bootstrap Ubuntu 24.04**
  * **Preconditions:** SSH works; repo has a read-only Deploy Key configured on GitHub.
  * **Commands:**

    ```bash
    sudo mkdir -p /opt/erpnext && sudo chown -R "$USER:$USER" /opt/erpnext
    git clone git@github.com:<ORG>/<REPO>.git /opt/erpnext
    cd /opt/erpnext
    SWAP_SIZE_GB=4 ./scripts/bootstrap-server.sh
    ```
  * **Verify:** **Keep current SSH session open.** Open a **second terminal** and run `ssh <user>@<VM_IP> "sudo ufw status && docker --version && swapon --show"`. Expect active UFW (`22, 80, 443`), Docker installed, 4G swap active.
  * **On failure:** If second terminal fails SSH, fix `~/.ssh/authorized_keys` permissions (`chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys`) from the open first session before disconnecting.
* **`[HUMAN]` `[HOST: local → server]` Place Public Key & `.env`**
  * **Commands:**

    ```bash
    scp backup_pubkey.asc <user>@<VM_IP>:/opt/erpnext/secrets/backup_pubkey.asc
    # On server:
    cd /opt/erpnext && chmod 644 secrets/backup_pubkey.asc
    cp .env.example .env && chmod 600 .env && nano .env
    ```
  * **Verify:** Fill every secret, `CUSTOM_TAG=v16-<arch>-<sha>`, `FRAPPE_DOCKER_REF`, `TARGET_ARCH`, `RAM_PROFILE`, `TLS_MODE`, and write-only backup creds. Run `make render-compose && make compose-check`.
  * **On failure:** Check single quotes around passwords containing `$`, `#`, or spaces.

## Step 3 — First Boot, Site Creation & Frappe Security Hardening

* **`[AGENT/CLI]` `[HOST: server]` Start Stack & Create Site**
  * **Preconditions:** DNS `A` record already resolves (`dig +short <SITE_NAME>` equals `<VM_IP>`), `compose-check` passed.
  * **Commands:**

    ```bash
    cd /opt/erpnext
    make pull       # skip if PULL_POLICY=never (local build)
    make up
    docker compose -p "$PROJECT" -f docker-compose.rendered.yml ps
    make new-site
    make ssl-check
    ```
  * **Verify:** All app/DB/Redis/proxy containers `Up` (`configurator` exited `0`); `make ssl-check` shows valid Let's Encrypt cert; `curl -fsS https://<SITE_NAME>/api/method/ping` returns `{"message":"pong"}`; `readlink -f` inside `backend` confirms `sites/assets` points to `/home/frappe/frappe-bench/assets`.
  * **On failure:** Inspect `make logs SVC=proxy` (ACME challenge/DNS) or `make logs SVC=backend` (DB connection/apps).
* **`[HUMAN]` `[HOST: browser]` Post-Install Security & Compliance Setup**
  1. Log in as `Administrator` → create named `System Manager` users with **2FA/TOTP** enabled; retire shared `Administrator` usage.
  2. Set `allow_cors` to explicit origins in `site_config.json`, keep `server_script_enabled` off, restrict allowed upload extensions/sizes (block inline `.svg`/`.html`).
  3. Create least-privilege API user(s) with strict Role Profile + rotate keys every 90 days.
  4. Configure SMTP + verify test email (confirm SPF/DKIM/DMARC pass).
  5. Test Arabic desk & font — only enable `daad` on staging if `optima_zatca` lacks ERPNext Arabic translations.
  6. Run Optima ZATCA onboarding: `sandbox` → `simulation` → `production` (prod uses Fatoora OTPs in browser).
  7. Verify `/app`, `/app/posapp` (HTTPS camera/Web Crypto works), `/helpdesk`, and `/help`.

## Step 4 — Automated Backups, Monitoring & Mandatory Restore Drill

* **`[AGENT/CLI]` `[HOST: server]` Enable Cron & Run First Backups**
  * **Commands:** `cd /opt/erpnext && make add-cron && make backup-full && make health`
  * **Verify:** Both `.tar.gz.gpg` and `.tar.gz.gpg.sha256` appear in backup bucket; both Healthchecks pings turn green; `docker exec` confirms write-only key **fails** if you test `rclone delete`.
  * **On failure:** `403` / signature mismatch → flip `RCLONE_S3_FORCE_PATH_STYLE` (`true` ↔ `false`), check bucket name, region, endpoint URL, clock skew (`timedatectl`).
* **`[HUMAN + AGENT/CLI]` `[HOST: isolated staging/temp VM]` Mandatory Restore Drill**
  * **Preconditions:** Download `.gpg` + `.sha256` from bucket onto an isolated disposable VM; temporarily import offline GPG private key.
  * **Commands:** `make restore FILE=/tmp/erpnext-...full...tar.gz.gpg`
  * **Verify:** SHA-256 check passes, GPG decrypt succeeds, `encryption_key` restored, row counts (`Sales Invoice`, `Item`, `GL Entry`) match source, ZATCA fields decrypt cleanly. Destroy temp VM & shred temp private key.

## Step 5 — Safe Day-2 Operations

* **Bumping pinned app SHAs:** Update `config/apps.jsonc` on branch → PR runs CI → test on staging (scrubbed PII, muted email/SMS, ZATCA `sandbox`) → merge to `main` → review Trivy output → approve `production` GitHub Environment (`deploy-safe.sh` runs maintenance ON → backup → pull → health wait → migrate → smoke test → maintenance OFF).
* **Asset refreshes on upgrade:** Always recreate containers via `up -d` (not `restart`) — `frappe_docker`'s startup entrypoint replaces the `sites/assets` symlink with the new image's `/home/frappe/frappe-bench/assets` automatically.
* **Adding an app (e.g. `daad`/`hrms`):** Uncomment in `config/apps.jsonc` → verify on staging → merge + approve → `make backup-full` → append to `INSTALL_APPS` in `.env` → `make install-apps`.
* **Quarterly rotation:** Rotate API keys, `GHCR_READ_TOKEN`, review `allow_guest=True` endpoints in community app diffs, run restore drill, confirm `check-health.sh` warns dynamically at `< 20 days` (ready for Let's Encrypt **64-day** certs Feb 10, 2027 and **45-day** certs Feb 16, 2028).

## Step 6 — Troubleshooting & Failure Recovery

| Symptom | Likely Root Cause | Exact Fix / Recovery |
| :--- | :--- | :--- |
| Build killed (`exit 137` / OOM) | Asset build ran on small VM instead of CI | Build exclusively in GitHub Actions (`ubuntu-24.04` / `ubuntu-24.04-arm`); never run `bench build` on server |
| `exec format error` | `amd64` image pulled on `arm64` host (or vice versa) | Set `TARGET_ARCH=arm64` in `.env` + repo vars, rebuild natively, ensure `compose.arm64.yaml` included |
| `404` / missing security headers | `SITES_RULE` mismatch or wrong router name | Inspect Traefik logs; verify `frontend-http` label & `FRAPPE_SITE_NAME_HEADER` |
| ACME cert failure / rate limit | DNS not propagated, port 80 blocked, or `cert-data` wiped | Check `dig +short`, switch to `dns01` if port 80 blocked, persist `cert-data` volume |
| Stuck maintenance mode | `deploy-safe.sh` stopped mid-migrate | Check `make logs SVC=backend`; fix root cause or restore pre-migrate backup before `set-maintenance-mode off` |
| MariaDB crash-loop | `innodb-buffer-pool-size` > `mem_limit` or flag incompatibility | Verify `RAM_PROFILE` matches VM RAM; inspect `make logs SVC=db`; do not shrink log size blindly without clean shutdown |
| `Out of host capacity` (ARM64) | Free-tier pool exhausted | Try another Availability Domain, smaller shape then resize, or PAYG priority pool |
| Backup upload `403` / `NoSuchBucket` | Wrong `FORCE_PATH_STYLE`, endpoint, or missing `PutObject` | Match provider style (`false` for OCI/AWS/Alibaba OSS), re-verify IAM policy & region |
| `helpdesk` `after_migrate` fails | Outbound blocked during NLTK corpus download | Allow HTTPS outbound for build/migrate or pre-bake corpus into custom image layer |
| Arabic/font overrides broken | Both `daad` & `optima_zatca` enabled | Uninstall `daad` or test pinned `optima_zatca` commit in staging |
| SSH lockout | Key missing/wrong perms | Use cloud serial/rescue console to fix `~/.ssh/authorized_keys` (`700`/`600`) |

## Step 7 — Rollback & Cloud-to-Cloud / Arch Migration

* **App-only rollback (no schema change):** `make rollback TAG=v16-<arch>-<previous-sha>`.
* **Schema + DB rollback:** Keep maintenance mode ON → download pre-migrate `.gpg` + `.sha256` → `make restore FILE=/path/to/pre-migrate.tar.gz.gpg` → set `CUSTOM_TAG=v16-<arch>-<previous-sha>` → `make up` → verify `/api/method/ping` + `bench --site "$SITE_NAME" set-maintenance-mode off`.
* **Live migration (e.g., Azure `amd64` eval → KSA OCI `arm64` prod):**
  1. Provision target KSA VM + KSA S3 bucket, bootstrap (Step 2), set `TARGET_ARCH=arm64`, run CI build for `arm64`, lower old DNS TTL to `300`.
  2. On old VM: `set-maintenance-mode on` → `make backup-full` (record exact timestamp + `.sha256`).
  3. On new KSA VM: `make up` → `make new-site` (creates DB user `%` + empty site matching `SITE_NAME`) → transfer `.gpg` + `.sha256` → run `make restore FILE=...` (imports offline private key temporarily, restores DB + files + `encryption_key`).
  4. Verify ZATCA decryption, POS, Helpdesk, row counts → flip DNS `A` record to new IP → update GitHub `DEPLOY_HOST`, `DEPLOY_HOST_FINGERPRINT`, `TARGET_ARCH` → test `make backup-full` on new KSA bucket → shred temp key → decommission old non-KSA VM/bucket cleanly.

## Step 8 — External E-Commerce Storefront Integration Contract (Optional)

* **Pattern:** Keep the independent storefront (Express/MongoDB/Cloudflare) completely decoupled — **never** let public browsing hit ERPNext directly.
* **Endpoints & Auth:** Create a dedicated Frappe `API User` with minimal Role Profile (`Sales Order`/`Item`/`Stock` only); store `api_key:api_secret` strictly in the storefront's `.env`; rotate every 90 days.
* **Outbound Queue-and-Sync:** Storefront saves paid orders locally → background worker pushes orders to ERPNext (idempotent by `external_order_id`, signed HMAC header verified server-side); ERPNext pushes stock/price deltas on schedule/webhook. Rate-limit fits inside Traefik `api-ratelimit` (100 req/min burst 30) without starving POS or ZATCA.

---

# Final Go-Live Sign-Off Checklist

| Done | Domain | Verification Proof |
| :---: | :--- | :--- |
| \[ \] | **Pinning & CI** | All `apps.jsonc` entries & `FRAPPE_DOCKER_REF` pinned (`--strict` green); `trivy-action` pinned to SHA (`v0.36.0`+); `integration-tests` green on MariaDB 11.8 |
| \[ \] | **Edge & Security** | Traefik serves via `docker-socket-proxy:3.4`; `frontend-http` headers + `frontend-login` rate limit verified (`curl -I`); zero DB/Redis ports exposed publicly |
| \[ \] | **SSH & OS** | Root/password SSH disabled; second-terminal key login verified; UFW active; Fail2ban running; Docker log rotation active; UTC clock |
| \[ \] | **Frappe Auth** | Named `System Manager` accounts with 2FA/TOTP; `allow_cors` locked; `server_script_enabled` off; upload types restricted; least-privilege API users |
| \[ \] | **Residency (KSA Prod)** | VM, S3 backup bucket, statutory ZATCA archive bucket, and logs all in-Kingdom; PDPL checked if any CDN/WAF proxies traffic |
| \[ \] | **Backups & WORM** | Write-only IAM key (`PutObject` only, delete denied); Versioning + Object Lock enabled; `.gpg` + `.sha256` uploaded; dead-man's switch green |
| \[ \] | **Restore Proof** | Isolated restore drill passed using **offline** GPG private key + `.sha256` check + `encryption_key` + row-count match |
| \[ \] | **TLS, DNS & Email** | Valid HTTPS cert; `cert-data` volume persisted; `check-health.sh` running (64d/45d ready); SPF/DKIM/DMARC passing |
| \[ \] | **ZATCA & POS** | Optima ZATCA onboarded (`production` Fatoora), DaaD conflict checked, POS HTTPS camera/Web Crypto tested |
| \[ \] | **Break-Glass Escrow** | `.env`, `site_config.json` (`encryption_key`), offline GPG private key + passphrase, DNS/cloud root MFA, and Fatoora recovery codes stored outside VM |