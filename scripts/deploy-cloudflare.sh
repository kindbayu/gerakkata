#!/usr/bin/env bash
set -euo pipefail

# Deploy GerakKata through a Cloudflare Tunnel without changing the Node/SQLite/FFmpeg
# architecture. Runs a dedicated production Next.js server (default port 8081) and the
# render worker alongside an optional cloudflared Quick Tunnel.
#
# Usage:
#   bash scripts/deploy-cloudflare.sh start                 # public temporary URL
#   ALLOWED_EMAILS="you@example.com" bash scripts/deploy-cloudflare.sh start
#   bash scripts/deploy-cloudflare.sh status
#   bash scripts/deploy-cloudflare.sh stop

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

COMMAND="${1:-start}"
PORT="${PORT:-8081}"
BIND_HOST="${BIND_HOST:-127.0.0.1}"
ORIGIN_URL="http://${BIND_HOST}:${PORT}"
ALLOWED_EMAILS="${ALLOWED_EMAILS:-}"
TUNNEL_TOKEN="${TUNNEL_TOKEN:-}"
PUBLIC_URL="${PUBLIC_URL:-}"
EDGE_VERIFY_TIMEOUT_SEC="${EDGE_VERIFY_TIMEOUT_SEC:-900}"
CLOUDFLARED_VERSION="${CLOUDFLARED_VERSION:-2026.12.2}"
RUN_DIR="$ROOT/storage/cloudflare"
WEB_PID_FILE="$RUN_DIR/web.pid"
WORKER_PID_FILE="$RUN_DIR/worker.pid"
TUNNEL_PID_FILE="$RUN_DIR/tunnel.pid"
TUNNEL_LOG="$RUN_DIR/tunnel.log"

mkdir -p "$RUN_DIR"

version_at_least() {
  # Compares YYYY.M.P version strings.
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" = "$2" ]
}

find_cloudflared() {
  if [ -x "$HOME/.local/bin/cloudflared" ]; then
    echo "$HOME/.local/bin/cloudflared"
  elif command -v cloudflared >/dev/null 2>&1; then
    command -v cloudflared
  else
    return 1
  fi
}

ensure_cloudflared() {
  local bin ver
  if bin="$(find_cloudflared)"; then
    ver="$("$bin" --version 2>/dev/null | awk '{print $3}' || true)"
    if [ -n "$ALLOWED_EMAILS" ] && ! version_at_least "$ver" "2026.9.2"; then
      echo "[deploy-cloudflare] Installed cloudflared ($ver) lacks --allowed-mail; installing $CLOUDFLARED_VERSION..." >&2
    else
      echo "$bin"
      return 0
    fi
  fi

  if [ "$(uname -s)" != "Linux" ]; then
    echo "[deploy-cloudflare] Automatic cloudflared install only supports Linux. Install cloudflared manually." >&2
    return 1
  fi

  local arch asset
  arch="$(uname -m)"
  case "$arch" in
    x86_64) asset="cloudflared-linux-amd64" ;;
    aarch64|arm64) asset="cloudflared-linux-arm64" ;;
    *)
      echo "[deploy-cloudflare] Unsupported architecture for automatic cloudflared install: $arch" >&2
      return 1
      ;;
  esac

  local dest="$HOME/.local/bin/cloudflared"
  mkdir -p "$(dirname "$dest")"
  echo "[deploy-cloudflare] Downloading cloudflared $CLOUDFLARED_VERSION to $dest..." >&2
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/${asset}" -o "$dest"
  chmod +x "$dest"
  echo "$dest"
}

stop_pid_group() {
  local pid_file="$1"
  local label="$2"
  if [ ! -f "$pid_file" ]; then
    return 0
  fi
  local pid
  pid="$(cat "$pid_file" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    local pgid
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
    if [ "$pgid" = "$pid" ]; then
      kill -- "-$pid" 2>/dev/null || true
    else
      kill "$pid" 2>/dev/null || true
    fi
    for _ in $(seq 1 20); do
      if ! kill -0 "$pid" 2>/dev/null; then break; fi
      sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
      if [ "$pgid" = "$pid" ]; then
        kill -9 -- "-$pid" 2>/dev/null || true
      else
        kill -9 "$pid" 2>/dev/null || true
      fi
    fi
    echo "[deploy-cloudflare] Stopped $label (PID $pid)."
  fi
  rm -f "$pid_file"
}

start_detached() {
  local pid_file="$1"
  shift
  setsid "$@" >>"$RUN_DIR/$(basename "$pid_file" .pid).log" 2>&1 < /dev/null &
  echo $! > "$pid_file"
}

extract_tunnel_url() {
  [ -f "$TUNNEL_LOG" ] || return 1
  grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$TUNNEL_LOG" | head -n 1
}

start_all() {
  echo "[deploy-cloudflare] Checking render dependencies (FFmpeg, Chrome)..."
  bash scripts/ensure-render-deps.sh

  if [ ! -f .env ]; then
    cp .env.example .env
    echo "[deploy-cloudflare] Created .env from .env.example."
  fi

  local cloudflared_bin
  cloudflared_bin="$(ensure_cloudflared)"

  echo "[deploy-cloudflare] Preparing Prisma client and SQLite schema..."
  npx prisma generate
  npx prisma migrate deploy

  if [ "${SKIP_BUILD:-0}" != "1" ]; then
    echo "[deploy-cloudflare] Building Next.js for production..."
    npm run build
  elif [ ! -f .next/BUILD_ID ]; then
    echo "[deploy-cloudflare] SKIP_BUILD=1 set but .next/BUILD_ID is missing; building..."
    npm run build
  fi

  stop_pid_group "$TUNNEL_PID_FILE" "tunnel"
  stop_pid_group "$WORKER_PID_FILE" "worker"
  stop_pid_group "$WEB_PID_FILE" "web"
  rm -f "$TUNNEL_LOG"

  echo "[deploy-cloudflare] Starting production Next.js at $ORIGIN_URL..."
  start_detached "$WEB_PID_FILE" node node_modules/next/dist/bin/next start -H "$BIND_HOST" -p "$PORT"

  echo "[deploy-cloudflare] Starting render worker (1 job at a time)..."
  start_detached "$WORKER_PID_FILE" node node_modules/tsx/dist/cli.mjs src/worker/index.ts

  local ready=0
  for _ in $(seq 1 60); do
    if curl -fsS -m 3 "$ORIGIN_URL/api/health" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  if [ "$ready" -ne 1 ]; then
    echo "[deploy-cloudflare] Web server failed to become healthy. Last log lines:" >&2
    tail -n 30 "$RUN_DIR/web.log" >&2 || true
    exit 1
  fi

  echo "[deploy-cloudflare] Starting Cloudflare Tunnel -> $ORIGIN_URL..."
  local mail_args=()
  local public_url="$PUBLIC_URL"
  if [ -n "$TUNNEL_TOKEN" ]; then
    # Remotely-managed named tunnel: hostname is configured in the Cloudflare dashboard.
    # Pass the token via environment (not argv) so it is not exposed in process listings.
    (
      export TUNNEL_TOKEN
      exec setsid "$cloudflared_bin" tunnel --no-autoupdate run
    ) >>"$TUNNEL_LOG" 2>&1 < /dev/null &
    echo $! > "$TUNNEL_PID_FILE"
    sleep 3
    if [ -z "$public_url" ]; then
      echo "[deploy-cloudflare] TUNNEL_TOKEN set. Provide PUBLIC_URL=https://your-domain to enable public health checks."
    fi
  else
    if [ -n "$ALLOWED_EMAILS" ]; then
      mail_args+=(--allowed-mail "$ALLOWED_EMAILS")
    fi
    setsid "$cloudflared_bin" tunnel --no-autoupdate --url "$ORIGIN_URL" "${mail_args[@]}" \
      >>"$TUNNEL_LOG" 2>&1 < /dev/null &
    echo $! > "$TUNNEL_PID_FILE"

    for _ in $(seq 1 45); do
      public_url="$(extract_tunnel_url || true)"
      if [ -n "$public_url" ]; then break; fi
      if ! kill -0 "$(cat "$TUNNEL_PID_FILE")" 2>/dev/null; then
        echo "[deploy-cloudflare] cloudflared exited early. Last log lines:" >&2
        tail -n 30 "$TUNNEL_LOG" >&2 || true
        exit 1
      fi
      sleep 1
    done

    if [ -z "$public_url" ]; then
      echo "[deploy-cloudflare] Timed out waiting for a Quick Tunnel URL. Last log lines:" >&2
      tail -n 30 "$TUNNEL_LOG" >&2 || true
      exit 1
    fi
  fi

  echo "[deploy-cloudflare] Tunnel URL: $public_url"
  local edge_ready=0
  if [ -n "$public_url" ]; then
    echo "[deploy-cloudflare] Verifying public endpoint (Quick Tunnel DNS can take 2-14 min to publish)..."
    local waited=0
    while [ "$waited" -lt "$EDGE_VERIFY_TIMEOUT_SEC" ]; do
      if curl -fsS -m 10 "$public_url/api/health" 2>/dev/null | grep -q '"ok":true'; then
        edge_ready=1
        break
      fi
      sleep 15
      waited=$((waited + 15))
      if [ $((waited % 60)) -eq 0 ]; then
        echo "[deploy-cloudflare] Still waiting for public DNS/edge ($waited s elapsed)..."
      fi
    done
  fi

  echo
  echo "============================================================"
  echo " GerakKata is deployed via Cloudflare Tunnel"
  echo " URL:      $public_url"
  if [ -n "$ALLOWED_EMAILS" ] && [ -z "$TUNNEL_TOKEN" ]; then
    echo " Access:   Protected by Cloudflare email OTP for: $ALLOWED_EMAILS"
  elif [ -z "$TUNNEL_TOKEN" ]; then
    echo " Access:   PUBLIC (anyone with the link can use the app)"
    echo " Protect:  ALLOWED_EMAILS=\"you@example.com\" bash scripts/deploy-cloudflare.sh restart"
  else
    echo " Access:   Configured on your named tunnel (consider Cloudflare Access)"
  fi
  echo " Local:    $ORIGIN_URL (port 8080 dev server untouched)"
  echo " Logs:     $RUN_DIR/{web,worker,tunnel}.log"
  echo "============================================================"
  if [ "$edge_ready" -ne 1 ] && [ -n "$public_url" ]; then
    echo "[deploy-cloudflare] Public health check has not passed yet. Do NOT restart cloudflared"
    echo "  (restarting resets DNS publication). Check later with: bash $ROOT/scripts/deploy-cloudflare.sh status"
  fi
  echo

  if ! grep -qE '^GEMINI_API_KEY=.+[^"]' .env 2>/dev/null; then
    echo "[deploy-cloudflare] NOTE: GEMINI_API_KEY is empty in .env."
    echo "  Add your free key to .env and run: bash scripts/deploy-cloudflare.sh restart"
    echo "  (Storyboard JSON import and rendering still work without it.)"
  fi
}

status_all() {
  local name pid_file
  for name in web worker tunnel; do
    pid_file="$RUN_DIR/$name.pid"
    if [ -f "$pid_file" ] && kill -0 "$(cat "$pid_file" 2>/dev/null)" 2>/dev/null; then
      echo "$name: running (PID $(cat "$pid_file"))"
    else
      echo "$name: stopped"
    fi
  done
  local public_url
  public_url="${PUBLIC_URL:-$(extract_tunnel_url || true)}"
  if [ -n "$public_url" ]; then
    echo "URL: $public_url"
    curl -fsS -m 10 "$public_url/api/health" || echo "(public health check failed)"
    echo
  fi
}

case "$COMMAND" in
  start)
    start_all
    ;;
  restart)
    stop_pid_group "$TUNNEL_PID_FILE" "tunnel"
    stop_pid_group "$WORKER_PID_FILE" "worker"
    stop_pid_group "$WEB_PID_FILE" "web"
    start_all
    ;;
  stop)
    stop_pid_group "$TUNNEL_PID_FILE" "tunnel"
    stop_pid_group "$WORKER_PID_FILE" "worker"
    stop_pid_group "$WEB_PID_FILE" "web"
    ;;
  status)
    status_all
    ;;
  *)
    echo "Usage: $0 {start|restart|stop|status}" >&2
    exit 1
    ;;
esac
