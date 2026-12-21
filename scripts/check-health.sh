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
EXP_DATE="$(echo | openssl s_client -servername "$SITE_NAME" -connect "${SITE_NAME}:443" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || true)"
if [ -z "$EXP_DATE" ]; then
  echo "ALERT: Could not retrieve TLS certificate expiry for ${SITE_NAME}:443" >&2; FAIL=1
else
  EXP_EPOCH="$(date -d "$EXP_DATE" +%s 2>/dev/null || true)"
  NOW_EPOCH="$(date +%s)"
  if [ -z "$EXP_EPOCH" ]; then
    echo "ALERT: Could not parse TLS expiry date '${EXP_DATE}' for ${SITE_NAME}" >&2; FAIL=1
  else
    DAYS_LEFT="$(( (EXP_EPOCH - NOW_EPOCH) / 86400 ))"
    if [ "$DAYS_LEFT" -lt "${TLS_WARN_DAYS:-20}" ]; then
      echo "ALERT: TLS cert for ${SITE_NAME} expires in ${DAYS_LEFT} days (${EXP_DATE})" >&2; FAIL=1
    fi
  fi
fi

if [ "$FAIL" -eq 0 ] && [ -n "${ALERT_HEALTHCHECK_URL:-}" ]; then
  curl -fsS -m 10 --retry 3 "$ALERT_HEALTHCHECK_URL" >/dev/null || true
elif [ "$FAIL" -ne 0 ] && [ -n "${ALERT_HEALTHCHECK_URL:-}" ]; then
  curl -fsS -m 10 "${ALERT_HEALTHCHECK_URL}/fail" >/dev/null || true
fi

exit "$FAIL"
