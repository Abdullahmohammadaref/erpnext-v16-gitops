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

RESTORE_CMD="bench --site '${SITE_NAME}' restore --force --db-root-password \"\$MARIADB_ROOT_PW\""
if [ -n "$PUB_FILE" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp "$PUB_FILE" backend:/tmp/restore/public.tar
  RESTORE_CMD+=" --with-public-files /tmp/restore/public.tar"
fi
if [ -n "$PRIV_FILE" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp "$PRIV_FILE" backend:/tmp/restore/private.tar
  RESTORE_CMD+=" --with-private-files /tmp/restore/private.tar"
fi
RESTORE_CMD+=" /tmp/restore/db.sql.gz"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T -u 0 backend \
  bash -c "chown -R frappe:frappe /tmp/restore && chmod 700 /tmp/restore"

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
