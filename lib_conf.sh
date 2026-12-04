# lib_conf.sh — shared by start_server / stop_server: conf reading, the run
# name, the port overrides, exporting settings, fetching the source.

ini_get() {  # ini_get <section> <key> <file>
    awk -v want_s="$1" -v want_k="$2" '
        /^[[:space:]]*[;#]/ { next }
        /^[[:space:]]*\[/ {
            s = $0; sub(/^[[:space:]]*\[/, "", s); sub(/\][[:space:]]*$/, "", s); next
        }
        s == want_s && index($0, "=") {
            k = substr($0, 1, index($0, "=") - 1)
            v = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (k == want_k) { print v; exit }
        }
    ' "$3"
}

ini_keys() {  # ini_keys <section> <file>  -> "key=value" lines
    awk -v want_s="$1" '
        /^[[:space:]]*[;#]/ { next }
        /^[[:space:]]*\[/ {
            s = $0; sub(/^[[:space:]]*\[/, "", s); sub(/\][[:space:]]*$/, "", s); next
        }
        s == want_s && index($0, "=") {
            k = substr($0, 1, index($0, "=") - 1)
            v = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            print k "=" v
        }
    ' "$2"
}

# conf_parse_args <conf> [port=N] [db_port=N] [--source DIR]
# Sets CONF (absolute), NAME, PORT, DB_PORT, DATABASE_KIND (postgres|sqlite),
# RUN_DIR, SOURCE, SOURCE_KIND (git|dir).
conf_parse_args() {
    [ $# -ge 1 ] || { echo "usage: $(basename "$0") <conf> [port=N] [db_port=N] [--source DIR]" >&2; exit 1; }
    CONF="$1"; shift
    [ -f "$CONF" ] || { echo "ERROR: conf not found: $CONF" >&2; exit 1; }
    SOURCE=""; local port_override="" db_override=""
    while [ $# -gt 0 ]; do
        case "$1" in
            port=*)     port_override="${1#port=}" ;;
            db_port=*)  db_override="${1#db_port=}" ;;
            --source)   shift; SOURCE="$1" ;;
            --source=*) SOURCE="${1#--source=}" ;;
            *) echo "ERROR: unknown argument '$1' (only port=, db_port= and --source may be given)" >&2; exit 1 ;;
        esac
        shift
    done
    PORT="${port_override:-$(ini_get server port "$CONF")}"
    DB_PORT="${db_override:-$(ini_get server db_port "$CONF")}"
    DATABASE_KIND="$(ini_get server database "$CONF")"; DATABASE_KIND="${DATABASE_KIND:-postgres}"
    case "$DATABASE_KIND" in
        postgres)
            [ -n "$PORT" ] && [ -n "$DB_PORT" ] || { echo "ERROR: $CONF must set [server] port and db_port" >&2; exit 1; } ;;
        sqlite)
            [ -n "$PORT" ] || { echo "ERROR: $CONF must set [server] port" >&2; exit 1; } ;;
        *) echo "ERROR: $CONF: [server] database must be postgres or sqlite, not '$DATABASE_KIND'" >&2; exit 1 ;;
    esac
    CONF="$(cd "$(dirname "$CONF")" && pwd)/$(basename "$CONF")"   # absolute
    NAME="$(conf_run_name "$CONF" "$port_override" "$db_override")"
    RUN_DIR="$HERE/deployed/$NAME"
    # Where club_server comes from: --source, else [product] source. A git
    # URL (git@…, ssh://, https://, http://, or ending in .git) is cloned at
    # [product] ref into the run directory; anything else is a checkout used
    # in place. A relative directory is relative to the conf file, never to
    # the caller's directory, so a conf kept in a consumer repo can say
    # `source = ../../server/club_server`.
    [ -n "$SOURCE" ] || SOURCE="$(ini_get product source "$CONF")"
    [ -n "$SOURCE" ] || { echo "ERROR: $CONF must set [product] source (a checkout or a git URL), or pass --source" >&2; exit 1; }
    if source_is_git "$SOURCE"; then
        SOURCE_KIND=git
    else
        SOURCE_KIND=dir
        case "$SOURCE" in /*) ;; *) SOURCE="$(dirname "$CONF")/$SOURCE" ;; esac
        [ -d "$SOURCE" ] || { echo "ERROR: source checkout not found: $SOURCE" >&2; exit 1; }
        SOURCE="$(cd "$SOURCE" && pwd)"
    fi
}

source_is_git() {
    case "$1" in git@*|ssh://*|https://*|http://*|*.git) return 0 ;; *) return 1 ;; esac
}

# conf_run_name <abs conf> <port override> <db override>
# The absolute conf path with / replaced by __ and the extension dropped
# (tmux refuses dots in a session name), plus _<port>_<db_port> when the
# ports are overridden. Two confs of the same name in different repos, or
# the same conf run twice on different ports, therefore never collide.
conf_run_name() {
    local n="${1%.conf}"; n="${n#/}"; n="${n//\//__}"; n="${n//./_}"
    if [ -n "$2" ] || [ -n "$3" ]; then n="${n}_${PORT}_${DB_PORT}"; fi
    printf '%s' "$n"
}

# The folder every run on this machine sees (<shared> in a conf): how one
# service publishes a file, such as a public key, that another one reads.
SHARED_DIR="$HERE/deployed/shared"

# conf_value <value>: a conf value with its placeholders filled in:
# <port> the server port, <data> the run's data dir, <shared> SHARED_DIR.
conf_value() {
    local v="$1"
    v="${v//<port>/$PORT}"; v="${v//<data>/$RUN_DIR/data}"; v="${v//<shared>/$SHARED_DIR}"
    printf '%s' "$v"
}

conf_export_settings() {
    local data="$RUN_DIR/data"
    mkdir -p "$SHARED_DIR"
    export SERVER_PORT="$PORT" DB_PORT DATA_DIR="$data" DATABASE_KIND SHARED_DIR LOG_DIR="$RUN_DIR"
    # What to run. The defaults are club_server's, so a club conf needs none of these.
    export APP_MODULE="$(ini_get server app "$CONF")";    APP_MODULE="${APP_MODULE:-club_server.main:app}"
    export MIGRATE_CMD="$(ini_get server migrate "$CONF")"; MIGRATE_CMD="${MIGRATE_CMD:-alembic upgrade head}"
    export BOOTSTRAP_CMD="$(ini_get server bootstrap "$CONF")"; BOOTSTRAP_CMD="${BOOTSTRAP_CMD:-club_bootstrap}"
    export SETUP_CMD="$(conf_value "$(ini_get server setup "$CONF")")"
    export UV_EXTRAS="$(ini_get server extras "$CONF")"
    export BOOTSTRAP_PASSWORD="$(ini_get server bootstrap_password "$CONF")"
    local secret; secret="$(ini_get server secret_key "$CONF")"
    [ -n "$secret" ] && export SECRET_KEY="$secret"
    export DEBUG="$(ini_get server debug "$CONF")"; DEBUG="${DEBUG:-false}"
    if [ "$DATABASE_KIND" = postgres ]; then
        local db_user db_pass db_name db_driver
        db_user="$(ini_get server db_user "$CONF")";     db_user="${db_user:-myclub}"
        db_pass="$(ini_get server db_password "$CONF")"; db_pass="${db_pass:-devpass}"
        db_name="$(ini_get server db_name "$CONF")";     db_name="${db_name:-myclub}"
        db_driver="$(ini_get server db_driver "$CONF")"; db_driver="${db_driver:-asyncpg}"
        export POSTGRES_USER="$db_user" POSTGRES_PASSWORD="$db_pass" POSTGRES_DB="$db_name"
        export DATABASE_URL="postgresql+${db_driver}://${db_user}:${db_pass}@localhost:${DB_PORT}/${db_name}"
    else
        mkdir -p "$data/db"
        export DATABASE_URL="sqlite:///$data/db/server.db"
    fi
    export UPLOAD_DIR="$data/uploads" STATIC_DIR="$data/static"
    # Every [settings] key, upper-cased, placeholders filled in.
    local line k v
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        k="${line%%=*}"; v="$(conf_value "${line#*=}")"
        export "$(echo "$k" | tr '[:lower:]' '[:upper:]')=$v"
    done < <(ini_keys settings "$CONF")
    conf_write_processes
}

# Every [process.<name>] section becomes $RUN_DIR/process.<name>.env: a
# COMMAND line, then the section's other keys upper-cased, placeholders
# filled in. PROCESS_ENV_FILES lists them, colon-separated, for run_server.
conf_write_processes() {
    local name file line k v files=""
    rm -f "$RUN_DIR"/process.*.env
    mkdir -p "$RUN_DIR"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        file="$RUN_DIR/process.$name.env"
        : > "$file"
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            k="${line%%=*}"; v="$(conf_value "${line#*=}")"
            printf '%s=%s\n' "$(echo "$k" | tr '[:lower:]' '[:upper:]')" "$v" >> "$file"
        done < <(ini_keys "process.$name" "$CONF")
        grep -q '^COMMAND=.' "$file" || { echo "ERROR: $CONF: [process.$name] must set command" >&2; exit 1; }
        files="${files:+$files:}$file"
    done < <(awk '/^[[:space:]]*\[process\.[^]]+\][[:space:]]*$/ { s=$0; sub(/^[[:space:]]*\[process\./, "", s); sub(/\][[:space:]]*$/, "", s); print s }' "$CONF")
    export PROCESS_ENV_FILES="$files"
}

conf_fetch_source() {  # clone $SOURCE at [product] ref into $1, or update it
    local dir="$1" ref
    ref="$(ini_get product ref "$CONF")"; ref="${ref:-main}"
    if [ ! -d "$dir/.git" ]; then
        echo "==> cloning $SOURCE"; git clone --quiet "$SOURCE" "$dir"
    else
        git -C "$dir" fetch --quiet origin
    fi
    git -C "$dir" checkout --quiet "$ref"
    git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null | grep -qv HEAD && git -C "$dir" pull --quiet --ff-only || true
    echo "    source at $(git -C "$dir" rev-parse --short HEAD) ($ref)"
}
