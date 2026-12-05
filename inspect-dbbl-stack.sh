#!/usr/bin/env bash
set -euo pipefail

export TZ="${TZ:-Asia/Dhaka}"

PROJECT_DIR="${DBBL_COMPOSE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
GATEWAY_SERVICE="${GATEWAY_SERVICE:-dbbl-gateway}"
NGINX_SERVICE="${NGINX_SERVICE:-nginx}"
LEDGER_DB_PATH="${LEDGER_DB_PATH:-/data/ledger.db}"

cd "$PROJECT_DIR"

echo "=== 1. Docker Compose Service Status (${TZ}) ==="
docker compose ps

echo ""
echo "=== 2. PM2 Process Status (${GATEWAY_SERVICE}) ==="
if ! docker compose ps --services --filter "status=running" | grep -qx "$GATEWAY_SERVICE"; then
  echo "[ERROR] Service '${GATEWAY_SERVICE}' is not running." >&2
  exit 1
fi

if docker compose exec -T "$GATEWAY_SERVICE" command -v pm2 >/dev/null 2>&1; then
  docker compose exec -T "$GATEWAY_SERVICE" pm2 status
else
  echo "[WARN] 'pm2' CLI not found inside '${GATEWAY_SERVICE}'; checking running node processes instead:"
  docker compose exec -T "$GATEWAY_SERVICE" ps -ef | grep -E "node|pm2" || true
fi

echo ""
echo "=== 3. Nginx Configuration & Syntax Check (${NGINX_SERVICE}) ==="
if ! docker compose ps --services --filter "status=running" | grep -qx "$NGINX_SERVICE"; then
  echo "[ERROR] Service '${NGINX_SERVICE}' is not running." >&2
  exit 1
fi

docker compose exec -T "$NGINX_SERVICE" nginx -t
echo "[INFO] Active upstream & TLS directives in /etc/nginx/conf.d/default.conf:"
docker compose exec -T "$NGINX_SERVICE" sh -c "grep -E 'listen|server_name|ssl_certificate|proxy_pass' /etc/nginx/conf.d/default.conf || true"

echo ""
echo "=== 4. SQLite WAL Mode & Ledger Health (${LEDGER_DB_PATH}) ==="
docker compose exec -T "$GATEWAY_SERVICE" sh -c "
  set -e
  if [ ! -f '$LEDGER_DB_PATH' ]; then
    echo '[ERROR] SQLite database not found at $LEDGER_DB_PATH' >&2
    exit 1
  fi
  if ! command -v sqlite3 >/dev/null 2>&1; then
    echo '[ERROR] sqlite3 CLI not installed inside $GATEWAY_SERVICE' >&2
    exit 1
  fi
  JOURNAL_MODE=\$(sqlite3 '$LEDGER_DB_PATH' 'PRAGMA journal_mode;' | tr '[:upper:]' '[:lower:]')
  SYNCHRONOUS=\$(sqlite3 '$LEDGER_DB_PATH' 'PRAGMA synchronous;')
  INTEGRITY=\$(sqlite3 '$LEDGER_DB_PATH' 'PRAGMA integrity_check;')
  echo \"journal_mode = \${JOURNAL_MODE}\"
  echo \"synchronous  = \${SYNCHRONOUS}\"
  echo \"integrity    = \${INTEGRITY}\"

  if [ \"\$JOURNAL_MODE\" != 'wal' ]; then
    echo '[ERROR] Expected SQLite journal_mode to be wal, got: '\$JOURNAL_MODE >&2
    exit 1
  fi
  if [ \"\$INTEGRITY\" != 'ok' ]; then
    echo '[ERROR] SQLite integrity_check failed: '\$INTEGRITY >&2
    exit 1
  fi

  for tbl in transactions ledger_adjustments reconciliation_alerts; do
    EXISTS=\$(sqlite3 '$LEDGER_DB_PATH' \"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='\$tbl';\")
    if [ \"\$EXISTS\" -eq 1 ]; then
      CNT=\$(sqlite3 '$LEDGER_DB_PATH' \"SELECT COUNT(*) FROM \$tbl;\")
      echo \"table \$tbl rows = \$CNT\"
    else
      echo \"table \$tbl = missing\"
    fi
  done
"

echo ""
echo "[OK] All PM2, Nginx, and SQLite WAL checks passed."
