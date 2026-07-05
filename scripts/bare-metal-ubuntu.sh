#!/usr/bin/env bash
#
# bare-metal-ubuntu.sh — Run Multica on Ubuntu without Docker.
#
# Hosts the backend (Go), frontend (Next.js), and the multica CLI + agent
# daemon on bare metal, with advanced setup for email and login, and wires
# Claude Code as the AI agent runtime. No source changes are required: this
# uses the same binaries and build steps the Makefile already ships.
#
# Backend listens on 0.0.0.0:${PORT} (Go http.Server binds all interfaces).
# Frontend listens on 0.0.0.0:${FRONTEND_PORT} (next start -H 0.0.0.0), so the
# web UI is reachable as http://<host>:3000 — not pinned to 127.0.0.1 the way
# the Docker port mapping is.
#
# ---------------------------------------------------------------------------
# Usage:
#   scripts/bare-metal-ubuntu.sh [command] [--systemd]
#
# Commands:
#   all         install + configure + build + migrate + start   (default)
#   install     install prerequisites (Go, Node, pnpm, PostgreSQL)
#   configure   write .env (secrets, ports, email, login)
#   build       build backend, CLI, and frontend
#   migrate     run database migrations
#   start       start backend + frontend (background, or --systemd units)
#   stop        stop backend + frontend
#   status      show service status
#   cli         build/install the CLI and set up the agent daemon (Claude Code)
#
# Configuration is env-driven (prompted interactively when a TTY is present
# and a value is unset). Key variables — see the block below for all of them:
#   PUBLIC_HOST      hostname/IP browsers use (default: primary LAN IP)
#   PORT             backend port (default 8080)
#   FRONTEND_PORT    frontend port (default 3000)
#   EMAIL_MODE       resend | smtp | none
#   LOGIN_MODE       email | google | dev
#   INSTALL_CLAUDE   1 to npm-install Claude Code CLI during `cli`
# ---------------------------------------------------------------------------
set -euo pipefail

# Locate the repo root by walking up from the script's location until we find
# the workspace markers. This makes the script work whether it is placed in the
# repo root, in scripts/, or invoked from anywhere via an absolute path.
find_repo_root() {
  local d; d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  while [ "$d" != "/" ]; do
    if [ -f "$d/pnpm-workspace.yaml" ] && [ -f "$d/server/go.mod" ]; then
      printf '%s' "$d"; return 0
    fi
    d="$(dirname "$d")"
  done
  # Fall back to the current directory if it looks like the repo.
  if [ -f "./pnpm-workspace.yaml" ] && [ -f "./server/go.mod" ]; then
    pwd; return 0
  fi
  return 1
}

REPO_ROOT="$(find_repo_root)" || {
  echo "✗ Could not find the Multica repo root (looked for pnpm-workspace.yaml + server/go.mod)." >&2
  echo "  Place this script inside a cloned multica/ checkout and run it from there." >&2
  exit 1
}
cd "$REPO_ROOT"

STATE_DIR="$REPO_ROOT/.bare-metal"
LOG_DIR="$STATE_DIR/logs"
ENV_FILE="$REPO_ROOT/.env"

GO_VERSION="1.26.1"
NODE_MAJOR="22"

USE_SYSTEMD=0

# ---------------------------------------------------------------------------
# Pretty output
# ---------------------------------------------------------------------------
c_blue='\033[36m'; c_green='\033[32m'; c_yellow='\033[33m'; c_red='\033[31m'; c_off='\033[0m'
say()  { printf "${c_blue}==>${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}✓${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}!${c_off} %s\n" "$*" >&2; }
die()  { printf "${c_red}✗${c_off} %s\n" "$*" >&2; exit 1; }

SUDO=""
need_sudo() {
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 || die "This step needs root; install sudo or run as root."
    SUDO="sudo"
  fi
}

# ---------------------------------------------------------------------------
# Prerequisite installation
# ---------------------------------------------------------------------------
version_ge() { [ "$(printf '%s\n%s' "$1" "$2" | sort -V | head -1)" = "$2" ]; }

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) die "Unsupported CPU architecture: $(uname -m)" ;;
  esac
}

install_go() {
  if command -v go >/dev/null 2>&1; then
    local have; have="$(go version | awk '{print $3}' | sed 's/go//')"
    if version_ge "$have" "1.26.0"; then ok "Go $have already installed"; return; fi
    if version_ge "$have" "1.21.0"; then
      # Go 1.21+ honours the go.mod version pin (go 1.26.1) and auto-downloads
      # the matching toolchain on first build via GOTOOLCHAIN=auto. No manual
      # install needed — avoids fetching the full tarball.
      ok "Go $have present; toolchain will auto-fetch Go $GO_VERSION (go.mod pin) on build"
      return
    fi
    warn "Go $have is too old for auto-toolchain — installing Go $GO_VERSION"
  fi
  need_sudo
  local arch tarball; arch="$(detect_arch)"
  tarball="go${GO_VERSION}.linux-${arch}.tar.gz"
  say "Downloading Go $GO_VERSION ($arch)..."
  curl -fsSL "https://go.dev/dl/${tarball}" -o "/tmp/${tarball}"
  $SUDO rm -rf /usr/local/go
  $SUDO tar -C /usr/local -xzf "/tmp/${tarball}"
  rm -f "/tmp/${tarball}"
  export PATH="/usr/local/go/bin:$PATH"
  if ! grep -q '/usr/local/go/bin' /etc/profile.d/go.sh 2>/dev/null; then
    echo 'export PATH="/usr/local/go/bin:$PATH"' | $SUDO tee /etc/profile.d/go.sh >/dev/null
  fi
  ok "Go $(go version | awk '{print $3}') installed"
}

install_node() {
  if command -v node >/dev/null 2>&1; then
    local have; have="$(node -v | sed 's/v//')"
    if version_ge "$have" "20.0.0"; then ok "Node $have already installed"; return; fi
    warn "Node $have is older than 20 — upgrading to Node ${NODE_MAJOR}.x"
  fi
  need_sudo
  say "Installing Node.js ${NODE_MAJOR}.x from NodeSource..."
  curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | $SUDO -E bash -
  $SUDO apt-get install -y nodejs
  ok "Node $(node -v) installed"
}

install_pnpm() {
  if command -v pnpm >/dev/null 2>&1; then ok "pnpm $(pnpm -v) already installed"; return; fi
  say "Enabling pnpm via corepack..."
  need_sudo
  $SUDO corepack enable || true
  local pm; pm="$(node -p 'require("./package.json").packageManager' 2>/dev/null || echo pnpm)"
  $SUDO corepack prepare "$pm" --activate || npm install -g pnpm
  ok "pnpm $(pnpm -v) ready"
}

install_postgres() {
  # If an external DATABASE_URL is supplied and not localhost, do not touch PG.
  if [ -n "${DATABASE_URL:-}" ]; then
    case "$DATABASE_URL" in
      *@localhost*|*@127.0.0.1*|*@\[::1\]*) ;;
      *) ok "Using external DATABASE_URL; skipping local PostgreSQL install"; return ;;
    esac
  fi
  if command -v psql >/dev/null 2>&1 && pg_lsclusters 2>/dev/null | grep -q online; then
    ok "PostgreSQL already installed and running"
    return
  fi
  need_sudo
  if ! command -v psql >/dev/null 2>&1; then
    say "Installing PostgreSQL + contrib (provides pgcrypto)..."
    $SUDO apt-get update -y
    $SUDO apt-get install -y postgresql postgresql-contrib
  fi
  start_postgres
  ok "PostgreSQL installed and running"
}

start_postgres() {
  # Prefer systemd; fall back to pg_ctlcluster when PID 1 is not systemd
  # (e.g. inside containers), so the DB comes up either way.
  if $SUDO systemctl enable --now postgresql >/dev/null 2>&1 && pg_isready >/dev/null 2>&1; then
    return 0
  fi
  local ver; ver="$(pg_lsclusters -h 2>/dev/null | awk 'NR==1{print $1}')"
  if [ -n "$ver" ]; then
    say "systemd unavailable — starting cluster $ver/main directly..."
    $SUDO pg_ctlcluster "$ver" main start >/dev/null 2>&1 || true
  fi
  for _ in $(seq 1 20); do pg_isready >/dev/null 2>&1 && return 0; sleep 1; done
  pg_isready >/dev/null 2>&1 || warn "PostgreSQL did not report ready; check 'pg_lsclusters'."
}

# Run a command as the postgres OS superuser, whether we are root or not.
pg_super() {
  if [ "$(id -u)" -eq 0 ]; then
    runuser -u postgres -- "$@"
  else
    sudo -u postgres "$@"
  fi
}

provision_database() {
  # Only provision a local cluster; external DBs are the operator's job.
  case "${DATABASE_URL:-}" in
    *@localhost*|*@127.0.0.1*|*@\[::1\]*|"") ;;
    *) return ;;
  esac
  local db="${POSTGRES_DB:-multica}" user="${POSTGRES_USER:-multica}" pass="${POSTGRES_PASSWORD:-multica}"
  need_sudo
  say "Provisioning role '$user' and database '$db'..."
  pg_super psql -v ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${user}') THEN
    CREATE ROLE "${user}" LOGIN PASSWORD '${pass}';
  ELSE
    ALTER ROLE "${user}" WITH LOGIN PASSWORD '${pass}';
  END IF;
END
\$\$;
SQL
  if ! pg_super psql -tAc "SELECT 1 FROM pg_database WHERE datname='${db}'" | grep -q 1; then
    pg_super createdb -O "$user" "$db"
  fi
  # pgcrypto is the only hard-required extension (migration 001).
  pg_super psql -d "$db" -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS pgcrypto;' >/dev/null
  ok "Database '$db' ready with pgcrypto enabled"
}

install_base_packages() {
  # Base tools the build and this script rely on. Cheap and idempotent.
  local pkgs="ca-certificates curl git openssl make gcc build-essential lsof"
  local missing=0
  for c in curl git openssl make gcc; do command -v "$c" >/dev/null 2>&1 || missing=1; done
  if [ "$missing" -eq 1 ]; then
    need_sudo
    say "Installing base packages ($pkgs)..."
    $SUDO apt-get update -y
    # shellcheck disable=SC2086
    $SUDO apt-get install -y $pkgs
  fi
  ok "Base packages present"
}

cmd_install() {
  install_base_packages
  install_go
  install_node
  install_pnpm
  install_postgres
  provision_database
  ok "Prerequisites installed"
}

# ---------------------------------------------------------------------------
# .env configuration
# ---------------------------------------------------------------------------
set_env() {
  # set_env KEY VALUE — replace or append KEY=VALUE in $ENV_FILE
  local key="$1" val="$2"
  if grep -qE "^${key}=" "$ENV_FILE"; then
    # Use a temp file to avoid sed delimiter issues with URLs/secrets.
    awk -v k="$key" -v v="$val" 'BEGIN{FS=OFS="="} $1==k{print k"="v; next} {print}' "$ENV_FILE" > "$ENV_FILE.tmp"
    mv "$ENV_FILE.tmp" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
  fi
}

prompt_default() {
  # prompt_default VAR "Question" "default"
  local var="$1" q="$2" def="$3" cur
  cur="$(eval "printf '%s' \"\${$var:-}\"")"
  if [ -n "$cur" ]; then return; fi
  if [ -t 0 ]; then
    read -r -p "$q [$def]: " ans || true
    printf -v "$var" '%s' "${ans:-$def}"
  else
    printf -v "$var" '%s' "$def"
  fi
}

detect_lan_ip() { hostname -I 2>/dev/null | awk '{print $1}'; }

cmd_configure() {
  [ -f "$ENV_FILE" ] || { say "Creating .env from .env.example..."; cp .env.example "$ENV_FILE"; }

  local ip; ip="$(detect_lan_ip)"; [ -n "$ip" ] || ip="localhost"
  PUBLIC_HOST="${PUBLIC_HOST:-$ip}"
  PORT="${PORT:-8080}"
  FRONTEND_PORT="${FRONTEND_PORT:-3000}"

  # ---- Secrets ----
  local jwt pgpass
  jwt="$(openssl rand -hex 32)"
  set_env JWT_SECRET "$jwt"

  # Local DB credentials (only when no external DATABASE_URL was supplied)
  if [ -z "${DATABASE_URL:-}" ]; then
    pgpass="${POSTGRES_PASSWORD:-$(openssl rand -hex 24)}"
    POSTGRES_DB="${POSTGRES_DB:-multica}"
    POSTGRES_USER="${POSTGRES_USER:-multica}"
    POSTGRES_PASSWORD="$pgpass"
    export POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD
    set_env POSTGRES_DB "$POSTGRES_DB"
    set_env POSTGRES_USER "$POSTGRES_USER"
    set_env POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
    set_env DATABASE_URL "postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@localhost:5432/${POSTGRES_DB}?sslmode=disable"
  else
    set_env DATABASE_URL "$DATABASE_URL"
  fi

  # ---- Ports & public origin ----
  set_env PORT "$PORT"
  set_env FRONTEND_PORT "$FRONTEND_PORT"
  set_env APP_ENV "${APP_ENV:-production}"

  local origin="http://${PUBLIC_HOST}:${FRONTEND_PORT}"
  set_env FRONTEND_ORIGIN "$origin"
  set_env MULTICA_APP_URL "$origin"
  # The backend validates WebSocket Origin + HTTP CORS against this allowlist.
  # Without it, non-localhost browsers get 403 on the /ws upgrade.
  set_env CORS_ALLOWED_ORIGINS "$origin"
  set_env MULTICA_PUBLIC_URL "http://${PUBLIC_HOST}:${PORT}"

  # ---- Email (advanced) ----
  EMAIL_MODE="${EMAIL_MODE:-}"
  if [ -z "$EMAIL_MODE" ] && [ -t 0 ]; then
    echo "Email delivery for login codes:"
    echo "  1) resend  — Resend API (recommended for real email)"
    echo "  2) smtp    — your own SMTP server"
    echo "  3) none    — no email; login code is printed to backend logs"
    read -r -p "Choose [3]: " a || true
    case "${a:-3}" in 1) EMAIL_MODE=resend;; 2) EMAIL_MODE=smtp;; *) EMAIL_MODE=none;; esac
  fi
  EMAIL_MODE="${EMAIL_MODE:-none}"
  case "$EMAIL_MODE" in
    resend)
      prompt_default RESEND_API_KEY "Resend API key" ""
      prompt_default RESEND_FROM_EMAIL "From email" "noreply@${PUBLIC_HOST}"
      set_env RESEND_API_KEY "$RESEND_API_KEY"
      set_env RESEND_FROM_EMAIL "$RESEND_FROM_EMAIL"
      ;;
    smtp)
      prompt_default SMTP_HOST "SMTP host" ""
      prompt_default SMTP_PORT "SMTP port" "587"
      prompt_default SMTP_USERNAME "SMTP username" ""
      prompt_default SMTP_PASSWORD "SMTP password" ""
      prompt_default SMTP_TLS "SMTP TLS (true/false)" "true"
      prompt_default RESEND_FROM_EMAIL "From email" "noreply@${PUBLIC_HOST}"
      set_env SMTP_HOST "$SMTP_HOST"
      set_env SMTP_PORT "$SMTP_PORT"
      set_env SMTP_USERNAME "$SMTP_USERNAME"
      set_env SMTP_PASSWORD "$SMTP_PASSWORD"
      set_env SMTP_TLS "$SMTP_TLS"
      set_env RESEND_FROM_EMAIL "$RESEND_FROM_EMAIL"
      ;;
    none)
      warn "No email configured — login codes will be printed to the backend log."
      warn "  Read them with: $0 status   (or tail $LOG_DIR/backend.log)"
      ;;
  esac

  # ---- Login (advanced) ----
  LOGIN_MODE="${LOGIN_MODE:-email}"
  case "$LOGIN_MODE" in
    google)
      prompt_default GOOGLE_CLIENT_ID "Google OAuth client ID" ""
      prompt_default GOOGLE_CLIENT_SECRET "Google OAuth client secret" ""
      set_env GOOGLE_CLIENT_ID "$GOOGLE_CLIENT_ID"
      set_env GOOGLE_CLIENT_SECRET "$GOOGLE_CLIENT_SECRET"
      set_env GOOGLE_REDIRECT_URI "${origin}/auth/callback"
      ;;
    dev)
      # Deterministic fixed code for private/LAN testing only.
      set_env APP_ENV "development"
      set_env MULTICA_DEV_VERIFICATION_CODE "${MULTICA_DEV_VERIFICATION_CODE:-888888}"
      warn "Fixed dev login code enabled. NEVER use this on a public instance."
      ;;
    email) : ;;  # email-code login is the default; nothing extra to set
  esac

  # ---- Signup controls (optional) ----
  [ -n "${ALLOW_SIGNUP:-}" ]            && set_env ALLOW_SIGNUP "$ALLOW_SIGNUP"
  [ -n "${ALLOWED_EMAILS:-}" ]          && set_env ALLOWED_EMAILS "$ALLOWED_EMAILS"
  [ -n "${ALLOWED_EMAIL_DOMAINS:-}" ]   && set_env ALLOWED_EMAIL_DOMAINS "$ALLOWED_EMAIL_DOMAINS"
  [ -n "${DISABLE_WORKSPACE_CREATION:-}" ] && set_env DISABLE_WORKSPACE_CREATION "$DISABLE_WORKSPACE_CREATION"

  # ---- Frontend build-time URLs (so LAN browsers reach API + WebSocket) ----
  # HTTP is proxied same-origin through Next rewrites -> 127.0.0.1:PORT.
  set_env REMOTE_API_URL "http://127.0.0.1:${PORT}"
  # Next rewrites do NOT proxy the WS upgrade, so browsers must hit the backend
  # directly. Only needed when serving beyond localhost.
  if [ "$PUBLIC_HOST" != "localhost" ] && [ "$PUBLIC_HOST" != "127.0.0.1" ]; then
    set_env NEXT_PUBLIC_WS_URL "ws://${PUBLIC_HOST}:${PORT}/ws"
  fi

  ok ".env configured (public origin: $origin)"
}

load_env() { set -a; # shellcheck disable=SC1090
  . "$ENV_FILE"; set +a; }

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
cmd_build() {
  [ -f "$ENV_FILE" ] || die "No .env — run '$0 configure' first."
  command -v go >/dev/null 2>&1 || export PATH="/usr/local/go/bin:$PATH"

  say "Building backend, CLI, and migrate binaries..."
  make build

  say "Installing JS dependencies for the web app..."
  # Scope the install to the web app plus its workspace deps (core/ui/views).
  # This deliberately skips apps/desktop (Electron) and apps/mobile (Expo/RN),
  # which are not needed to serve the web UI and otherwise pull large native
  # binaries during postinstall. Belt-and-suspenders: skip those downloads too.
  export ELECTRON_SKIP_BINARY_DOWNLOAD=1
  export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
  pnpm install --filter "@multica/web..." --frozen-lockfile \
    || pnpm install --filter "@multica/web..."

  say "Building the web frontend (this can take a few minutes)..."
  load_env
  # REMOTE_API_URL / NEXT_PUBLIC_WS_URL are read from .env by next.config.ts.
  pnpm --filter @multica/web build
  ok "Build complete"
}

# ---------------------------------------------------------------------------
# Migrate
# ---------------------------------------------------------------------------
cmd_migrate() {
  [ -f "$ENV_FILE" ] || die "No .env — run '$0 configure' first."
  load_env
  if [ ! -x server/bin/migrate ]; then
    command -v go >/dev/null 2>&1 || export PATH="/usr/local/go/bin:$PATH"
    (cd server && go build -o bin/migrate ./cmd/migrate)
  fi
  say "Running database migrations..."
  ./server/bin/migrate up
  ok "Migrations applied"
}

# ---------------------------------------------------------------------------
# Start / stop (background nohup, or systemd units)
# ---------------------------------------------------------------------------
write_systemd_units() {
  need_sudo
  local user; user="${SUDO_USER:-$USER}"
  say "Writing systemd units (user: $user)..."
  $SUDO tee /etc/systemd/system/multica-backend.service >/dev/null <<UNIT
[Unit]
Description=Multica backend
After=network.target postgresql.service
[Service]
Type=simple
User=${user}
WorkingDirectory=${REPO_ROOT}
EnvironmentFile=${ENV_FILE}
ExecStart=${REPO_ROOT}/server/bin/server
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
  $SUDO tee /etc/systemd/system/multica-frontend.service >/dev/null <<UNIT
[Unit]
Description=Multica frontend
After=multica-backend.service
[Service]
Type=simple
User=${user}
WorkingDirectory=${REPO_ROOT}/apps/web
EnvironmentFile=${ENV_FILE}
Environment=HOSTNAME=0.0.0.0
ExecStart=$(command -v pnpm) --filter @multica/web exec next start -H 0.0.0.0 -p ${FRONTEND_PORT:-3000}
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now multica-backend multica-frontend
  ok "systemd services started: multica-backend, multica-frontend"
}

cmd_start() {
  [ -f "$ENV_FILE" ] || die "No .env — run '$0 configure' first."
  [ -x server/bin/server ] || die "Backend not built — run '$0 build' first."
  load_env

  if [ "$USE_SYSTEMD" -eq 1 ]; then write_systemd_units; return; fi

  mkdir -p "$LOG_DIR"
  command -v go >/dev/null 2>&1 || export PATH="/usr/local/go/bin:$PATH"

  # </dev/null detaches stdin so the launcher never blocks waiting on the
  # backgrounded services (or on any grandchild that inherits fds).
  say "Starting backend on 0.0.0.0:${PORT:-8080}..."
  nohup ./server/bin/server >"$LOG_DIR/backend.log" 2>&1 </dev/null &
  echo $! > "$STATE_DIR/backend.pid"
  disown || true

  say "Starting frontend on 0.0.0.0:${FRONTEND_PORT:-3000}..."
  HOSTNAME=0.0.0.0 nohup pnpm --filter @multica/web exec next start -H 0.0.0.0 -p "${FRONTEND_PORT:-3000}" \
      >"$LOG_DIR/frontend.log" 2>&1 </dev/null &
  echo $! > "$STATE_DIR/frontend.pid"
  disown || true

  sleep 2
  echo
  ok "Multica is starting."
  echo "  Frontend: http://${PUBLIC_HOST:-localhost}:${FRONTEND_PORT:-3000}"
  echo "  Backend:  http://${PUBLIC_HOST:-localhost}:${PORT:-8080}"
  echo "  Logs:     $LOG_DIR/{backend,frontend}.log"
  if [ "${EMAIL_MODE:-none}" = "none" ] && [ "${LOGIN_MODE:-email}" = "email" ]; then
    echo "  Login code appears in $LOG_DIR/backend.log (grep '[DEV] Verification code')."
  fi
}

_kill_pid() { local f="$1"; [ -f "$f" ] || return 0; local p; p="$(cat "$f")"; kill "$p" 2>/dev/null || true; rm -f "$f"; }

_kill_port() {
  # Kill whatever listens on a TCP port. next start spawns a child next-server
  # process, so killing the recorded pnpm PID alone can orphan the listener.
  local port="$1"
  if command -v lsof >/dev/null 2>&1; then
    lsof -ti:"$port" 2>/dev/null | xargs -r kill 2>/dev/null || true
  elif command -v fuser >/dev/null 2>&1; then
    fuser -k "${port}/tcp" 2>/dev/null || true
  fi
}

cmd_stop() {
  if [ "$USE_SYSTEMD" -eq 1 ] || systemctl is-active --quiet multica-backend 2>/dev/null; then
    need_sudo
    $SUDO systemctl stop multica-frontend multica-backend 2>/dev/null || true
    ok "systemd services stopped"
    return
  fi
  load_env 2>/dev/null || true
  say "Stopping background services..."
  _kill_pid "$STATE_DIR/frontend.pid"
  _kill_pid "$STATE_DIR/backend.pid"
  _kill_port "${FRONTEND_PORT:-3000}"
  _kill_port "${PORT:-8080}"
  ok "Stopped"
}

cmd_status() {
  load_env 2>/dev/null || true
  local burl="http://127.0.0.1:${PORT:-8080}/health"
  printf "Backend  (%s): " "$burl"
  curl -sf "$burl" >/dev/null 2>&1 && echo "up" || echo "down"
  printf "Frontend (:%s): " "${FRONTEND_PORT:-3000}"
  curl -sf "http://127.0.0.1:${FRONTEND_PORT:-3000}" >/dev/null 2>&1 && echo "up" || echo "down"
  [ -f "$LOG_DIR/backend.log" ] && { echo "--- recent backend log ---"; tail -n 15 "$LOG_DIR/backend.log"; } || true
}

# ---------------------------------------------------------------------------
# CLI + agent daemon (Claude Code)
# ---------------------------------------------------------------------------
cmd_cli() {
  [ -f "$ENV_FILE" ] || die "No .env — run '$0 configure' first."
  load_env
  command -v go >/dev/null 2>&1 || export PATH="/usr/local/go/bin:$PATH"

  if [ ! -x server/bin/multica ]; then
    say "Building the multica CLI..."
    make build
  fi
  need_sudo
  $SUDO install -m 0755 server/bin/multica /usr/local/bin/multica
  ok "multica CLI installed to /usr/local/bin/multica"

  # AI agent runtime: Claude Code CLI must be on PATH as `claude`.
  if ! command -v claude >/dev/null 2>&1; then
    if [ "${INSTALL_CLAUDE:-0}" = "1" ]; then
      say "Installing Claude Code CLI (npm i -g @anthropic-ai/claude-code)..."
      $SUDO npm install -g @anthropic-ai/claude-code
    else
      warn "Claude Code CLI ('claude') not found on PATH."
      warn "Install it (https://docs.anthropic.com/en/docs/claude-code), or re-run with INSTALL_CLAUDE=1."
    fi
  fi
  command -v claude >/dev/null 2>&1 && ok "Claude Code detected: $(command -v claude)"

  say "Configuring the CLI for this self-host and starting the daemon..."
  echo "  A browser login step is required. Running:"
  echo "    multica setup self-host --server-url http://${PUBLIC_HOST}:${PORT} --app-url http://${PUBLIC_HOST}:${FRONTEND_PORT}"
  multica setup self-host \
    --server-url "http://${PUBLIC_HOST}:${PORT}" \
    --app-url "http://${PUBLIC_HOST}:${FRONTEND_PORT}" || {
      warn "CLI setup did not complete (browser login may be needed on this host)."
      warn "Finish manually with the command above, then: multica daemon start"
      return
    }
  ok "CLI configured and daemon started. Check with: multica daemon status"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
COMMAND="all"
for arg in "$@"; do
  case "$arg" in
    --systemd) USE_SYSTEMD=1 ;;
    install|configure|build|migrate|start|stop|status|cli|all) COMMAND="$arg" ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) die "Unknown argument: $arg (try --help)" ;;
  esac
done

case "$COMMAND" in
  install)   cmd_install ;;
  configure) cmd_configure ;;
  build)     cmd_build ;;
  migrate)   cmd_migrate ;;
  start)     cmd_start ;;
  stop)      cmd_stop ;;
  status)    cmd_status ;;
  cli)       cmd_cli ;;
  all)
    cmd_install
    cmd_configure
    cmd_build
    cmd_migrate
    cmd_start
    echo
    ok "Done. Next: connect the agent daemon with '$0 cli' (needs Claude Code + a browser login)."
    ;;
esac
