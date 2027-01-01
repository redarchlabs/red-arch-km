#!/usr/bin/env bash
# run-stack.sh — start (or stop) the full KM2 development stack.
#
#   ./run-stack.sh            start everything (always restarts host API+UI; infra idempotent)
#   ./run-stack.sh restart    alias for start (host API+UI are always killed and relaunched)
#   ./run-stack.sh stop       stop host processes + app containers (infra keeps running)
#   ./run-stack.sh --rebuild  rebuild brain-api + worker images from source, drop their
#                             containers, then start (use after changing worker/brain code;
#                             combine with a mode, e.g. `restart --rebuild`)
#
# Start ALWAYS kills any existing host API/UI first, so a stale dev server
# (e.g. one still serving an out-of-date .next build after a rebuild) can never
# linger on :8000/:$UI_PORT and shadow the fresh one.
#
# The dev stack is a hybrid:
#   docker : postgres(5433) redis qdrant neo4j | brain-api(8020) | celery worker + beat
#   host   : FastAPI api via uvicorn (8000)    | Next.js UI dev server ($UI_PORT, default 3002)
#
# Host processes read .env.host (localhost URLs, Clerk issuer, e2e test mode);
# containers read .env. Keep OPENAI_API_KEY/BRAIN_API_KEY in sync between them.
set -euo pipefail
cd "$(dirname "$0")"

ENV_HOST=.env.host
API_LOG=/tmp/km2_api_dev.log
UI_LOG=/tmp/km2_ui_dev.log
# Which port the Next dev server binds. NOT 3000: that is Next's own default, so
# every other Next project on this machine wants it too — and `stop` frees this
# port by killing whatever LISTENs on it, which on a shared 3000 means killing
# somebody else's dev server. Owning an unfashionable port is what makes that
# safe. Override with `UI_PORT=3005 ./run-stack.sh` when 3002 is taken as well.
UI_PORT="${UI_PORT:-3002}"
# Args: an optional mode (start|restart|stop) plus an optional --rebuild flag,
# in any order. `rebuild` on its own means "rebuild then start".
MODE=start
REBUILD=0
for arg in "$@"; do
  case "$arg" in
    --rebuild|-r|rebuild) REBUILD=1 ;;
    start|restart|stop)   MODE="$arg" ;;
    *) echo "ERROR: unknown argument '$arg' (expected start|restart|stop|--rebuild)" >&2; exit 2 ;;
  esac
done

# Optional extra compose layer, set by ./run-local.sh to redirect brain-api at locally
# hosted models. Empty by default, so a plain run of this script is unchanged.
COMPOSE_OVERRIDE=()
[ -n "${KM2_COMPOSE_OVERRIDE:-}" ] && COMPOSE_OVERRIDE=(-f "$KM2_COMPOSE_OVERRIDE")

say() { printf '\033[1;36m[stack]\033[0m %s\n' "$*"; }

api_up() { curl -sf -m 2 http://localhost:8000/healthz >/dev/null 2>&1; }
ui_up()  { curl -sf -m 2 -o /dev/null "http://localhost:${UI_PORT}/login" 2>/dev/null; }
# brain-api warms the query path (one embedding + one chat completion) before it
# binds :8020. Against local llama.cpp that is ~10s, well past the point where
# next dev answers — so it has to be waited on, not just probed once.
brain_up() { curl -sf -m 2 http://localhost:8020/healthz >/dev/null 2>&1; }

# Free the given TCP port by killing whatever LISTENs on it (this stack owns
# :8000 and :$UI_PORT). TERM first, then KILL if it clings.
free_port() {
  local port="$1" pids
  pids="$(lsof -ti "tcp:${port}" -sTCP:LISTEN 2>/dev/null || true)"
  [ -z "$pids" ] && return 0
  kill $pids 2>/dev/null || true
  sleep 1
  pids="$(lsof -ti "tcp:${port}" -sTCP:LISTEN 2>/dev/null || true)"
  [ -n "$pids" ] && kill -9 $pids 2>/dev/null || true
  return 0
}

stop_host() {
  # API: match the uvicorn cmdline, then make sure :8000 is actually free.
  pkill -f 'uvicorn api\.main:app' 2>/dev/null || true
  free_port 8000 && say "stopped api" || true

  # UI: kill THIS repo's Next dev launcher (repo-scoped path, so we never touch
  # another project's dev server), then free :$UI_PORT — the detached
  # 'next-server' child that actually holds the port does NOT contain 'next dev'
  # in its cmdline, which is why 'pkill -f "next dev"' left stale servers behind.
  #
  # free_port is indiscriminate: it kills whoever holds the port, ours or not.
  # That is only safe while this stack owns the port outright, which is the whole
  # reason UI_PORT defaults off 3000 — every Next project defaults there, so on
  # 3000 this line would reach into a neighbouring app and stop it.
  pkill -f "$PWD/ui/node_modules/.bin/next" 2>/dev/null || true
  free_port "$UI_PORT" && say "stopped ui" || true
}

if [ "$MODE" = "stop" ]; then
  stop_host
  docker stop km2_brain_api km2_worker_fixed km2_beat 2>/dev/null || true
  say "app stopped (infra containers left running; 'make down' stops those too)"
  exit 0
fi

if [ ! -f "$ENV_HOST" ]; then
  echo "ERROR: $ENV_HOST missing — copy .env and adjust URLs to localhost (see docs/DEVELOPMENT.md)" >&2
  exit 1
fi

# --- 1. infrastructure containers -------------------------------------------
say "infrastructure (postgres/redis/qdrant/neo4j)…"
docker compose --env-file .env -f docker/docker-compose.infra.yml up -d

# Service-name DNS aliases: the app containers reach these as redis/qdrant/
# postgres/neo4j. Compose-created containers can lack the aliases when stacks
# were mixed, so re-assert them idempotently.
for pair in "km2_redis redis" "km2_qdrant qdrant" "km2_postgres postgres" "km2_neo4j neo4j" "km2_minio minio" "km2_mailpit mailpit"; do
  set -- $pair
  cname=$1; alias=$2
  if ! docker inspect -f '{{json .NetworkSettings.Networks.km2_network.Aliases}}' "$cname" 2>/dev/null | grep -q "\"$alias\""; then
    docker network disconnect km2_network "$cname" 2>/dev/null || true
    docker network connect --alias "$alias" --alias "$cname" km2_network "$cname"
    say "added network alias '$alias' -> $cname"
  fi
done

# --- 1b. database migrations --------------------------------------------------
# Bring the schema to head before anything reads it. Without this, a freshly
# pulled migration (a new table/column) leaves the API 500ing with
# "relation ... does not exist" until someone runs `make migrate` by hand.
# `make migrate` includes .env and targets postgres on localhost:5433.
say "waiting for postgres…"
for _ in $(seq 1 30); do
  docker exec km2_postgres pg_isready -q >/dev/null 2>&1 && break
  sleep 1
done
say "migrations (alembic upgrade head)…"
make migrate

# --- 1c. optional image rebuild (--rebuild) ----------------------------------
# Rebuild the app images from source and drop the running app containers so the
# steps below recreate them from the fresh image. Needed after changing worker/
# brain-api code, since this script otherwise reuses the existing image and the
# already-created km2_worker_fixed / km2_beat / km2_brain_api containers.
if [ "$REBUILD" = "1" ]; then
  say "rebuilding brain-api + worker images from source…"
  docker compose --env-file .env -f docker/docker-compose.yml "${COMPOSE_OVERRIDE[@]}" build brain-api worker
  say "removing app containers so they recreate from the fresh image…"
  docker rm -f km2_worker_fixed km2_beat km2_brain_api 2>/dev/null || true
fi

# --- 2. brain-api (python, RAG) ----------------------------------------------
say "brain-api…"
docker compose --env-file .env -f docker/docker-compose.yml "${COMPOSE_OVERRIDE[@]}" up -d --no-deps --force-recreate brain-api

# --- 3. celery worker ---------------------------------------------------------
# Custom container: the compose service's URLs point at the wrong hosts for
# this hybrid layout (host api, dockerized brain).
if ! docker ps --format '{{.Names}}' | grep -q '^km2_worker_fixed$'; then
  say "worker…"
  docker start km2_worker_fixed 2>/dev/null || {
    GATEWAY=$(docker network inspect km2_network -f '{{(index .IPAM.Config 0).Gateway}}')
    # Where a container reaches THIS host. The network gateway, normally — but rootless docker
    # started with --disable-host-loopback cannot reach the host through it at all, and then
    # the worker's status reports to the host api silently fail: documents ingest and stay
    # PENDING forever. Such a host sets KM2_CONTAINER_HOST to a real host address (a LAN or
    # Tailscale IP) instead.
    HOST_FOR_CONTAINERS="${KM2_CONTAINER_HOST:-$GATEWAY}"
    # Local-inference mode (./run-local.sh) exports OPENAI_BASE_URL for the HOST api as
    # 127.0.0.1, which inside a container means the container itself — rewrite it onto the
    # docker gateway so the worker's LLM actions reach the same llama.cpp chat server as
    # brain-api. Unset (a plain ./run-stack.sh) ⇒ hosted OpenAI, exactly as before.
    LLM_ENV=()
    [ -n "${OPENAI_BASE_URL:-}" ] &&
      LLM_ENV=(-e "OPENAI_BASE_URL=http://${HOST_FOR_CONTAINERS}:${LOCAL_CHAT_PORT:-8099}/v1")
    docker run -d --name km2_worker_fixed --network km2_network --env-file .env \
      -e CELERY_BROKER_URL=redis://redis:6379/0 \
      -e CELERY_RESULT_BACKEND=redis://redis:6379/1 \
      -e DATABASE_URL="postgresql+asyncpg://redarch:redarch123@postgres:5432/redarch_km" \
      -e BRAIN_API_URL=http://brain-api:8020 \
      -e API_URL="http://${HOST_FOR_CONTAINERS}:8000" \
      ${LLM_ENV[@]+"${LLM_ENV[@]}"} \
      docker-worker celery -A worker.celery_app worker --loglevel=info --concurrency=4
  }
fi

# --- 3b. celery beat (scheduler) ----------------------------------------------
# Beat fires the periodic tasks — the workflow outbox sweep (every 10s) and
# partition maintenance. The worker only *executes* tasks; without beat,
# sweep_outbox is never enqueued and the workflow outbox never drains (create/
# update events pile up as 'pending' and no workflow ever runs). Kept as a
# separate single-process container: one scheduler regardless of worker
# concurrency, so periodic tasks are never double-fired.
if ! docker ps --format '{{.Names}}' | grep -q '^km2_beat$'; then
  say "beat…"
  docker start km2_beat 2>/dev/null || \
    docker run -d --name km2_beat --network km2_network --env-file .env \
      -e CELERY_BROKER_URL=redis://redis:6379/0 \
      -e CELERY_RESULT_BACKEND=redis://redis:6379/1 \
      docker-worker celery -A worker.celery_app beat --loglevel=info \
        --schedule /tmp/celerybeat-schedule
fi

# --- 4. host processes (uvicorn API + next dev UI) ----------------------------
# Always kill any existing host API/UI first so a stale process can't linger.
say "stopping any existing host api/ui…"
stop_host
sleep 1

say "api…"
# 0.0.0.0 so the worker container can reach status callbacks via the docker
# gateway. Dev-only trade-off: the API is reachable on your LAN.
setsid nohup .venv/bin/uvicorn api.main:app \
  --env-file "$ENV_HOST" --host 0.0.0.0 --port 8000 \
  --app-dir services/api/src >"$API_LOG" 2>&1 </dev/null &

# --- 5. UI (next dev) ----------------------------------------------------------
say "ui…"
# PORT is how `next dev` is told where to bind without editing package.json, so
# the port stays a property of how the stack is RUN rather than of the app.
(cd ui && PORT="$UI_PORT" setsid nohup npm run dev >"$UI_LOG" 2>&1 </dev/null &)

# --- 6. wait + report -----------------------------------------------------------
say "waiting for health…"
for _ in $(seq 1 60); do
  api_up && ui_up && brain_up && break
  sleep 1
done

status() { if eval "$2"; then echo "  ✅ $1"; else echo "  ❌ $1  (log: $3)"; fi; }
echo
status "api        http://localhost:8000" api_up "$API_LOG"
status "ui         http://localhost:${UI_PORT}" ui_up "$UI_LOG"
status "brain-api  http://localhost:8020" brain_up "docker logs km2_brain_api"
status "mailpit    http://localhost:8025" "curl -sf -m 2 -o /dev/null http://localhost:8025" "docker logs km2_mailpit"
status "worker" "docker ps --format '{{.Names}}' | grep -q km2_worker_fixed" "docker logs km2_worker_fixed"
status "beat" "docker ps --format '{{.Names}}' | grep -q km2_beat" "docker logs km2_beat"
echo
say "first-run? check '$API_LOG' for the setup token banner, then open /setup"
