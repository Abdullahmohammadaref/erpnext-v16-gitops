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
│   ├── compose.override.yaml         # 8 GB baseline app/redis/proxy limits + rate limits (no db service)
│   ├── compose.profile-4g.yaml       # Eval / 4 GB RAM app/redis override (~4.34 GiB incl. proxy & DB)
│   ├── compose.profile-16g.yaml      # Comfortable / 12-16+ GB RAM app/redis override
│   ├── compose.arm64.yaml            # ARM64 platform override for app/redis/proxy services
│   ├── compose.db.yaml               # In-stack MariaDB 11.8 baseline (USE_EXTERNAL_DB=false only)
│   ├── compose.db-4g.yaml            # In-stack MariaDB 11.8 4 GB override
│   ├── compose.db-16g.yaml           # In-stack MariaDB 11.8 16 GB override
│   ├── compose.db-arm64.yaml         # In-stack MariaDB ARM64 platform override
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

## Canonical Repository Files (Single Source of Truth)

To prevent documentation drift, full file contents live directly in the repository rather than being duplicated in this runbook:

- Root config & automation: [`.gitignore`](.gitignore), [`.env.example`](.env.example), [`Makefile`](Makefile)
- CI/CD workflow: [`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml)
- App pinning: [`config/apps.jsonc`](config/apps.jsonc) *(Note: `optima_zatca`'s README recommends `daad` for Arabic ERPNext translations, Almarai font, and the SAR symbol; keep `daad` disabled until verified in staging.)*
- Docker Compose overlays:
  - [`docker/compose.https.yaml`](docker/compose.https.yaml) — Standalone Traefik v3.8 HTTP-01 + socket-proxy
  - [`docker/compose.dns01.example.yaml`](docker/compose.dns01.example.yaml) — Optional DNS-01 template
  - [`docker/compose.override.yaml`](docker/compose.override.yaml) — 8 GB baseline app/redis/proxy limits & rate limits
  - [`docker/compose.profile-4g.yaml`](docker/compose.profile-4g.yaml) — 4 GB RAM tier app/redis override *(~4.34 GiB combined before OS overhead; 4 GB swapfile required)*
  - [`docker/compose.profile-16g.yaml`](docker/compose.profile-16g.yaml) — 12–16+ GB RAM tier app/redis override
  - [`docker/compose.arm64.yaml`](docker/compose.arm64.yaml) — ARM64 platform override (non-DB services)
  - [`docker/compose.db.yaml`](docker/compose.db.yaml), [`docker/compose.db-4g.yaml`](docker/compose.db-4g.yaml), [`docker/compose.db-16g.yaml`](docker/compose.db-16g.yaml), [`docker/compose.db-arm64.yaml`](docker/compose.db-arm64.yaml) — In-stack MariaDB 11.8 overrides (`USE_EXTERNAL_DB=false` only)
  - [`docker/compose.external-db.yaml`](docker/compose.external-db.yaml) — External/managed MariaDB override (`USE_EXTERNAL_DB=true`)
  - [`docker/compose.monitoring.yaml`](docker/compose.monitoring.yaml) — Optional Uptime Kuma (`louislam/uptime-kuma:2-slim`, localhost-bound)
- Operational scripts:
  - [`scripts/build_apps_json.py`](scripts/build_apps_json.py)
  - [`scripts/bootstrap-server.sh`](scripts/bootstrap-server.sh)
  - [`scripts/backup-to-s3.sh`](scripts/backup-to-s3.sh)
  - [`scripts/restore-from-s3.sh`](scripts/restore-from-s3.sh)
  - [`scripts/deploy-safe.sh`](scripts/deploy-safe.sh)
  - [`scripts/check-health.sh`](scripts/check-health.sh)
  - [`scripts/update-duckdns.sh`](scripts/update-duckdns.sh)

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
    ssh-keyscan -t ed25519 <VM_IP> 2>/dev/null | ssh-keygen -lf - | awk '{print $2}'   # outputs SHA256:... for DEPLOY_HOST_FINGERPRINT (if handshake negotiates ECDSA, check ssh_host_ecdsa_key.pub)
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
  5. Test Arabic desk & font — `optima_zatca`'s README recommends `daad` for Arabic ERPNext translations, Almarai font, and the SAR symbol; verify `daad` on staging before enabling in production.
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