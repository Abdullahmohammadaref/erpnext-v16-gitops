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
OLD_TAG="${CUSTOM_TAG:-}"
MIGRATION_STARTED=0
STACK_UPDATED=0
PROFILE_ARGS=()
if [ "${ENABLE_MONITORING:-false}" = "true" ]; then
  PROFILE_ARGS=(--profile monitoring)
fi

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
    make render-compose || true
    if [ "$STACK_UPDATED" -eq 1 ]; then
      docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "${PROFILE_ARGS[@]}" up -d --remove-orphans || true
    fi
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
if [ "${PULL_POLICY:-missing}" != "never" ]; then
  if [ -n "${GHCR_READ_TOKEN:-}" ] && [ -n "${GHCR_USERNAME:-}" ]; then
    printf '%s' "$GHCR_READ_TOKEN" | docker login ghcr.io -u "$GHCR_USERNAME" --password-stdin
  fi
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" pull
fi
STACK_UPDATED=1
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "${PROFILE_ARGS[@]}" up -d --remove-orphans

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
