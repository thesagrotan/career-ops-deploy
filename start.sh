#!/usr/bin/env bash
# career-ops + opencode single-container supervisor.
#
# Service 1: career-ops web UI  -> port 4317 (env: UI_PORT)
# Service 2: opencode web       -> port 4096 (env: OPENCODE_PORT)
#
# Both operate on the SAME persistent workspace (/data/career-ops), so CVs,
# data, reports and opencode's auth/sessions survive container redeploys.

set -euo pipefail

# ---- configuration (all overridable via Coolify env vars) -------------------
export WORKSPACE="${CAREER_OPS_WORKSPACE:-/data/career-ops}"
export CAREER_OPS_REPO="${CAREER_OPS_REPO:-https://github.com/santifer/career-ops.git}"
export CAREER_OPS_BRANCH="${CAREER_OPS_BRANCH:-main}"
export HOST="${HOST:-0.0.0.0}"
export UI_PORT="${UI_PORT:-4317}"
export OPENCODE_PORT="${OPENCODE_PORT:-4096}"
export OPENCODE_VERSION_PIN="1.62.1"  # must match the base image's Chromium

# opencode state (auth.json, sessions, logs) -> volume, so API keys/sessions
# are not lost on redeploy. Honors XDG_*_HOME (see @opencode/core global.ts).
export XDG_DATA_HOME="${XDG_DATA_HOME:-$WORKSPACE/.xdg/data}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$WORKSPACE/.xdg/config}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$WORKSPACE/.xdg/cache}"
export XDG_STATE_HOME="${XDG_STATE_HOME:-$WORKSPACE/.xdg/state}"

export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
export NO_OPEN=1
export OPENCODE_DISABLE_AUTOUPDATE=1

log() { printf '[career-ops] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

# npm install only when node_modules is missing or the lockfile is newer than
# the installed tree (keeps boots fast; set FORCE_NPM_INSTALL=1 to bypass).
reinstall_needed() {
  [ "${FORCE_NPM_INSTALL:-0}" = "1" ] && return 0
  [ ! -f node_modules/.package-lock.json ] && return 0
  [ "$1" -nt node_modules/.package-lock.json ] && return 0
  [ "$2" -nt node_modules/.package-lock.json ] && return 0
  return 1
}

# ---- 1. provision the persistent workspace --------------------------------
mkdir -p "$WORKSPACE"
cd "$WORKSPACE"

if [ ! -d .git ]; then
  log "cloning career-ops ($CAREER_OPS_BRANCH) into $WORKSPACE ..."
  git clone --depth 1 --branch "$CAREER_OPS_BRANCH" "$CAREER_OPS_REPO" .
  [ -f package.json ] || die "clone failed: no package.json in $WORKSPACE"
else
  if [ "${AUTO_UPDATE:-1}" = "1" ]; then
    log "auto-updating checkout (git pull --ff-only origin $CAREER_OPS_BRANCH) ..."
    git fetch --prune origin "$CAREER_OPS_BRANCH" 2>/dev/null || true
    git pull --ff-only origin "$CAREER_OPS_BRANCH" 2>/dev/null \
      || log "WARN: git pull skipped (uncommitted local changes?)"
  else
    log "AUTO_UPDATE=0 — skipping git pull"
  fi
fi

[ -f web/package.json ] || die "web/package.json not found — is CAREER_OPS_REPO the web-enabled checkout?"

# ---- 2. npm install (ARM: compiles native modules for the Ampere CPU) -------
if reinstall_needed package.json package-lock.json; then
  log "npm install (core) ..."
  npm install --no-audit --no-fund
else
  log "core node_modules up to date — skipping npm install"
fi

cd "$WORKSPACE/web"
if reinstall_needed package.json package-lock.json; then
  log "npm install (web) ..."
  # NODE_ENV=production is set image-wide; next build needs devDependencies
  # (e.g. @tailwindcss/postcss), so install them explicitly.
  npm install --no-audit --no-fund --include=dev
fi

# Align playwright-core to the Chromium revision shipped in the base image
# (1.62.1), without touching tracked package.json/lockfile.
if [ -d node_modules/playwright-core ]; then
  INSTALLED=$(node -p "require('./node_modules/playwright-core/package.json').version" 2>/dev/null || echo none)
else
  INSTALLED=none
fi
if [ "$INSTALLED" != "$OPENCODE_VERSION_PIN" ]; then
  log "aligning playwright-core to $OPENCODE_VERSION_PIN (was $INSTALLED) ..."
  # keep devDependencies: this reconcile would otherwise prune the dev tree
  # (NODE_ENV=production), removing e.g. @tailwindcss/postcss needed by next build.
  npm install --no-save --no-audit --no-fund --include=dev "playwright-core@$OPENCODE_VERSION_PIN"
fi

# ---- 3. production build of the web UI (once; marker = .next/BUILD_ID) ------
if [ "${BUILD_ALWAYS:-0}" = "1" ] || [ ! -f .next/BUILD_ID ]; then
  log "next build (first boot takes a few minutes) ..."
  npm run build
else
  log "web build present — skipping (set BUILD_ALWAYS=1 to force)"
fi
cd "$WORKSPACE"

# ---- 4. git identity (opencode + career-ops scripts commit in the workspace) -
git config --global user.name  "${GIT_NAME:-Career-Ops Bot}"
git config --global user.email "${GIT_EMAIL:-opencode@career-ops.local}"

# ---- 5. opencode state guard ----------------------------------------------
# opencode's SQLite schema is NOT backward-compatible: a DB written by a newer
# opencode (e.g. 1.18.x) crashes an older pinned one (1.15.x) with DrizzleError
# ("table project already exists"), turning every instance-routed endpoint
# (/path /project /provider) into a 500 and breaking the web folder picker.
# This guard backs up and resets the DB whenever the version that wrote it
# differs from the installed pin, so the pinned version always boots against
# its own schema. API keys (auth.json, XDG_CONFIG_HOME) are preserved; only
# sessions/project state in the DB are lost on a reset.
OC_STATE_DIR="${XDG_DATA_HOME}/opencode"
OC_DB="${OC_STATE_DIR}/opencode.db"
OC_DB_VERSION="${OC_STATE_DIR}/.schema-version"

ensure_opencode_db_schema() {
  local installed
  installed="$(opencode --version 2>/dev/null | tr -d '[:space:]')"
  [ -n "$installed" ] || installed="unknown"

  [ -f "$OC_DB" ] || { log "no existing opencode DB — starting fresh ($installed)"; return 0; }

  local marked
  marked="$(cat "$OC_DB_VERSION" 2>/dev/null | tr -d '[:space:]' || true)"

  local stale=0
  if [ -n "$marked" ]; then
    if [ "$marked" != "$installed" ]; then
      log "opencode DB written by $marked, pinned to $installed — schema drift, resetting state"
      stale=1
    else
      log "opencode DB schema matches pin ($installed)"
    fi
  else
    # No marker yet (pre-guard DB). Detect a newer-version DB by the presence
    # of tables/migrations that only newer opencode creates.
    if grep -aqE "session_input_inbox|session_context_epoch|project_directory" "$OC_DB" 2>/dev/null; then
      log "opencode DB shows newer-version tables — resetting state"
      stale=1
    else
      log "opencode DB has no version marker but looks compatible — keeping"
    fi
  fi

  if [ "$stale" = "1" ]; then
    local stamp backup
    stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    backup="${OC_STATE_DIR}/backup/opencode.db.${stamp}"
    mkdir -p "$(dirname "$backup")"
    if cp "$OC_DB" "$backup" 2>/dev/null; then
      log "backed up stale opencode DB to $backup"
    else
      log "WARN: could not back up old opencode DB (continuing)"
    fi
    rm -f "$OC_DB" "$OC_DB-wal" "$OC_DB-shm"
    log "removed stale opencode DB — $installed will create a fresh one"
  fi

  printf '%s\n' "$installed" > "$OC_DB_VERSION" 2>/dev/null || true
}

# ---- 6. launch both services ----------------------------------------------
# OPENCODE_TEST_HOME points opencode web's folder picker (and `~` expansion)
# at the workspace's parent (e.g. /data for /data/career-ops), so the picker
# lists the workspace folder itself. Without it the picker starts at the root
# user's /home and name search is scoped there, so career-ops can't be found.
ensure_opencode_db_schema

PICKER_HOME="$(dirname "$WORKSPACE")"
log "starting opencode on ${HOST}:${OPENCODE_PORT} (workspace $WORKSPACE) ..."
OPENCODE_TEST_HOME="$PICKER_HOME" opencode serve --port "$OPENCODE_PORT" --hostname "$HOST" &
OPENCODE_PID=$!

log "starting career-ops web on ${HOST}:${UI_PORT} ..."
( cd "$WORKSPACE/web" && exec npm run start -- -p "$UI_PORT" -H "$HOST" ) &
WEB_PID=$!

log "services up: career web = http://${HOST}:${UI_PORT}  opencode = http://${HOST}:${OPENCODE_PORT}"

forward() { kill -TERM "$OPENCODE_PID" "$WEB_PID" 2>/dev/null || true; }
trap forward TERM INT

# Portable supervision: block until one of the services exits, then tear down
# the other and exit so the orchestrator (Coolify/tini) restarts the container.
STATUS=0
while kill -0 "$OPENCODE_PID" 2>/dev/null && kill -0 "$WEB_PID" 2>/dev/null; do
  sleep 1
done
if ! kill -0 "$OPENCODE_PID" 2>/dev/null; then wait "$OPENCODE_PID" 2>/dev/null || STATUS=$?; fi
if ! kill -0 "$WEB_PID" 2>/dev/null; then wait "$WEB_PID" 2>/dev/null || STATUS=$?; fi
log "a service exited (status=$STATUS) — stopping the other and exiting for restart"
kill -TERM "$OPENCODE_PID" "$WEB_PID" 2>/dev/null || true
sleep 1
kill -KILL "$OPENCODE_PID" "$WEB_PID" 2>/dev/null || true
exit "$STATUS"
