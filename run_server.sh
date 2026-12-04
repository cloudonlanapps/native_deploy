#!/usr/bin/env bash
#
# run_server — layer 3: run a server natively from the environment alone
# (club_server by default; any server following the same contract).
#
# Everything comes from environment variables; nothing is defaulted here.
# `start_server.sh <conf>` (layer 2) exports them from a conf file; this script
# is what runs when every one of them is set by hand instead.
#
# Its own variables:
#   SERVER_DIR          the server's checkout (holds pyproject.toml)
#   SERVER_PORT         port uvicorn listens on
#   DATA_DIR            directory for the database, uploads, static and logs
#   DATABASE_KIND       postgres (default: a cluster on DB_PORT) or sqlite
#   DB_PORT             PostgreSQL port (postgres only)
#   BOOTSTRAP_PASSWORD  password for BOOTSTRAP_CMD (not needed when it is "none")
#   DEBUG               "true" runs uvicorn with --reload (optional)
#
# What to run, each defaulting to club_server's:
#   APP_MODULE          club_server.main:app
#   MIGRATE_CMD         alembic upgrade head
#   BOOTSTRAP_CMD       club_bootstrap; "none" skips it
#   SETUP_CMD           optional shell command run first, the venv on PATH
#   UV_EXTRAS           optional uv extras, comma-separated
#   PROCESS_ENV_FILES   optional, colon-separated: one file per extra process
#                       (a COMMAND= line, then its own settings), started
#                       beside uvicorn, logged to LOG_DIR/<name>.log
#
# Plus whatever the server's settings require. For club_server that is
# DATABASE_URL, SECRET_KEY, UPLOAD_DIR, STATIC_DIR, CORS_ALLOWED_ORIGINS, the
# club identity and the email settings; the server refuses to start without
# them, and so does this. Another server checks its own.
#
# Steps: start the cluster (postgres; start_db.sh, carried here), uv sync, the
# setup command, migrate, bootstrap, the extra processes, uvicorn in the
# foreground. Ctrl+C stops uvicorn, then the processes and the cluster.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

APP_MODULE="${APP_MODULE:-club_server.main:app}"
MIGRATE_CMD="${MIGRATE_CMD:-alembic upgrade head}"
BOOTSTRAP_CMD="${BOOTSTRAP_CMD:-club_bootstrap}"
DATABASE_KIND="${DATABASE_KIND:-postgres}"
LOG_DIR="${LOG_DIR:-$DATA_DIR}"

required=(SERVER_DIR SERVER_PORT DATA_DIR DATABASE_URL)
[ "$DATABASE_KIND" = postgres ] && required+=(DB_PORT)
[ "$BOOTSTRAP_CMD" = none ] || required+=(BOOTSTRAP_PASSWORD)
if [ "$APP_MODULE" = "club_server.main:app" ]; then
    required+=(SECRET_KEY UPLOAD_DIR STATIC_DIR CORS_ALLOWED_ORIGINS
               CLUB_NAME CLUB_SHORT_NAME LOGIN_URL SERVER_BASE_URL
               EMAIL_FROM_TRANSACTIONAL EMAIL_FROM_BROADCAST EMAIL_THEME_COLOR)
fi
missing=()
for v in "${required[@]}"; do
    [ -n "${!v:-}" ] || missing+=("$v")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "ERROR: run_server needs these environment variables set: ${missing[*]}" >&2
    exit 1
fi
[ -f "$SERVER_DIR/pyproject.toml" ] || { echo "ERROR: SERVER_DIR=$SERVER_DIR is not a server checkout" >&2; exit 1; }

echo "==> run_server"
echo "    server:   http://localhost:$SERVER_PORT   (debug: ${DEBUG:-false})"
echo "    app:      $APP_MODULE"
echo "    database: $DATABASE_KIND${DB_PORT:+ (port $DB_PORT)}"
echo "    data:     $DATA_DIR"
echo "    source:   $SERVER_DIR"
mkdir -p "$DATA_DIR" "${UPLOAD_DIR:-$DATA_DIR/uploads}" "${STATIC_DIR:-$DATA_DIR/static}"

pids=()
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
    rm -f "$LOG_DIR/processes.pid"
    if [ "$DATABASE_KIND" = postgres ]; then "$HERE/start_db.sh" --stop --data-dir "$DATA_DIR"; fi
}
trap cleanup EXIT

if [ "$DATABASE_KIND" = postgres ]; then
    "$HERE/start_db.sh" --db-port "$DB_PORT" --data-dir "$DATA_DIR"
fi

cd "$SERVER_DIR"
extras=()
IFS=',' read -r -a _ex <<<"${UV_EXTRAS:-}"
for e in ${_ex[@]+"${_ex[@]}"}; do e="${e// /}"; [ -n "$e" ] && extras+=(--extra "$e"); done
echo "==> uv sync ${extras[*]}"; uv sync --frozen ${extras[@]+"${extras[@]}"}
run() { uv run --frozen ${extras[@]+"${extras[@]}"} "$@"; }
if [ -n "${SETUP_CMD:-}" ]; then echo "==> setup: $SETUP_CMD"; run bash -c "$SETUP_CMD"; fi
echo "==> migrate: $MIGRATE_CMD"; read -r -a _mig <<<"$MIGRATE_CMD"; run "${_mig[@]}"
if [ "$BOOTSTRAP_CMD" != none ]; then
    echo "==> bootstrap: $BOOTSTRAP_CMD"; read -r -a _boot <<<"$BOOTSTRAP_CMD"
    run "${_boot[@]}" "$BOOTSTRAP_PASSWORD"
fi

# The extra processes, each in a subshell with its own settings.
IFS=':' read -r -a _procs <<<"${PROCESS_ENV_FILES:-}"
for f in ${_procs[@]+"${_procs[@]}"}; do
    [ -f "$f" ] || { echo "ERROR: no process file $f" >&2; exit 1; }
    name="$(basename "$f" .env)"; name="${name#process.}"
    (
        cmd=""
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            k="${line%%=*}"; v="${line#*=}"
            if [ "$k" = COMMAND ]; then cmd="$v"; else export "$k=$v"; fi
        done < "$f"
        read -r -a argv <<<"$cmd"
        exec uv run --frozen ${extras[@]+"${extras[@]}"} "${argv[@]}"
    ) > "$LOG_DIR/$name.log" 2>&1 &
    pids+=("$!")
    echo "==> process $name (pid $!): log $LOG_DIR/$name.log"
done
[ ${#pids[@]} -gt 0 ] && printf '%s\n' "${pids[@]}" > "$LOG_DIR/processes.pid"

args=("$APP_MODULE" --host 0.0.0.0 --port "$SERVER_PORT")
[ "${DEBUG:-false}" = "true" ] && args+=(--reload)
echo "==> uvicorn ${args[*]}"
run uvicorn "${args[@]}"
