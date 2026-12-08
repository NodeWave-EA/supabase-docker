#!/usr/bin/env bash
# Atomic PostgreSQL cluster backup (pg_dumpall) + pgsodium Vault root key backup.

cmd_backup() {
  local OUT_DIR="${BACKUP_DIR:-backups}"
  local KEEP_COUNT="${BACKUP_KEEP:-14}"
  local CONTAINER_OVERRIDE=""
  local BACKUP_KEY=true
  local QUIET=false

  while [ $# -gt 0 ]; do
    case "$1" in
    -o | --out-dir)
      [ $# -ge 2 ] || die "$1 requires a value."
      OUT_DIR="$2"
      shift 2
      ;;
    --out-dir=*)
      OUT_DIR="${1#*=}"
      shift
      ;;
    -k | --keep)
      [ $# -ge 2 ] || die "$1 requires a value."
      KEEP_COUNT="$2"
      shift 2
      ;;
    --keep=*)
      KEEP_COUNT="${1#*=}"
      shift
      ;;
    -c | --container)
      [ $# -ge 2 ] || die "$1 requires a value."
      CONTAINER_OVERRIDE="$2"
      shift 2
      ;;
    --container=*)
      CONTAINER_OVERRIDE="${1#*=}"
      shift
      ;;
    --no-key)
      BACKUP_KEY=false
      shift
      ;;
    -q | --quiet)
      QUIET=true
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh backup [OPTIONS]

Create an atomic, integrity-verified PostgreSQL cluster backup (pg_dumpall)
along with the pgsodium encryption root key and automatic retention pruning.

Options:
  -o, --out-dir <dir>       Backup destination directory (default: ./backups)
  -k, --keep <number>       Number of recent backups to retain; 0 = keep all (default: 14)
  -c, --container <name>    Explicit Postgres container name (auto-detected by default)
      --no-key              Skip backing up pgsodium_root.key
  -q, --quiet               Suppress progress messages (prints only backup path on success)
  -h, --help                Show this help message

Environment variables (.env):
  BACKUP_DIR                Default output directory (default: backups)
  BACKUP_KEEP               Default retention count (default: 14)
EOF
      return 0
      ;;
    *)
      die "Unknown option '$1' for backup. Run './nodewave/manage.sh backup --help'."
      ;;
    esac
  done

  [[ "$KEEP_COUNT" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer."

  # Resolve Project Name & Target DB Container
  local PROJECT_NAME=""
  local env_candidate
  for env_candidate in .env .env.production .env.development; do
    if [ -f "$env_candidate" ]; then
      PROJECT_NAME=$(env_get "COMPOSE_PROJECT_NAME" "$env_candidate")
      [ -n "$PROJECT_NAME" ] && break
    fi
  done
  [ -z "$PROJECT_NAME" ] && PROJECT_NAME="supabase"

  local DB_CONTAINER=""
  if [ -n "$CONTAINER_OVERRIDE" ]; then
    DB_CONTAINER="$CONTAINER_OVERRIDE"
  elif [ -f .env ] && docker compose ps --status running --services 2>/dev/null | grep -qx "db"; then
    DB_CONTAINER=$(docker compose ps -q db 2>/dev/null | head -n 1)
  else
    DB_CONTAINER=$(docker ps --filter "status=running" --format '{{.Names}}\t{{.Image}}' |
      awk -F'\t' '$1 == "supabase-db" || $1 ~ /-db(-1)?$/ || $2 ~ /supabase\/postgres/ { print $1; exit }')
  fi

  [ -n "$DB_CONTAINER" ] || die "No running Supabase Postgres container found. Start the stack or pass --container <name>."

  local DB_STATUS
  DB_STATUS=$(docker inspect -f '{{.State.Status}}' "$DB_CONTAINER" 2>/dev/null || echo "missing")
  [ "$DB_STATUS" = "running" ] || die "Container '$DB_CONTAINER' is not running (status: $DB_STATUS)."

  mkdir -p "$OUT_DIR"
  local STAMP BASE_NAME FINAL_SQL TMP_SQL FINAL_SHA FINAL_KEY
  STAMP=$(date -u +"%Y%m%dT%H%M%SZ")
  BASE_NAME="${PROJECT_NAME}-db-${STAMP}"
  FINAL_SQL="${OUT_DIR}/${BASE_NAME}.sql.gz"
  TMP_SQL="${OUT_DIR}/.${BASE_NAME}.sql.gz.tmp"
  FINAL_SHA="${FINAL_SQL}.sha256"
  FINAL_KEY="${OUT_DIR}/${BASE_NAME}.pgsodium.key"

  # Ensure temporary partial dump is removed if interrupted or failed
  # shellcheck disable=SC2064
  trap "rm -f '$TMP_SQL'" RETURN

  local START_TS
  START_TS=$(date +%s)
  [ "$QUIET" = true ] || info "Backing up database from container '${DB_CONTAINER}'..."

  if ! docker exec -i "$DB_CONTAINER" pg_dumpall -U supabase_admin --clean --if-exists | gzip -9 >"$TMP_SQL"; then
    die "pg_dumpall failed; aborted without writing a partial backup."
  fi

  gzip -t "$TMP_SQL" || die "Backup archive failed gzip integrity verification."
  local UNCOMPRESSED_BYTES
  UNCOMPRESSED_BYTES=$(gzip -dc "$TMP_SQL" | head -c 1024 | wc -c | tr -d ' ')
  [ "$UNCOMPRESSED_BYTES" -gt 0 ] || die "Backup archive is empty."

  chmod 600 "$TMP_SQL"
  mv "$TMP_SQL" "$FINAL_SQL"

  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && sha256sum "$(basename "$FINAL_SQL")") >"$FINAL_SHA"
    chmod 600 "$FINAL_SHA"
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && shasum -a 256 "$(basename "$FINAL_SQL")") >"$FINAL_SHA"
    chmod 600 "$FINAL_SHA"
  fi

  local KEY_SAVED=false
  if [ "$BACKUP_KEY" = true ]; then
    if docker exec "$DB_CONTAINER" test -f /etc/postgresql-custom/pgsodium_root.key 2>/dev/null; then
      docker cp "${DB_CONTAINER}:/etc/postgresql-custom/pgsodium_root.key" "$FINAL_KEY"
      chmod 600 "$FINAL_KEY"
      KEY_SAVED=true
    fi
  fi

  local PRUNED=0
  if [ "$KEEP_COUNT" -gt 0 ]; then
    shopt -s nullglob
    local EXISTING=()
    mapfile -t EXISTING < <(printf '%s\n' "${OUT_DIR}/${PROJECT_NAME}-db-"*.sql.gz | sort -r)
    shopt -u nullglob

    if [ "${#EXISTING[@]}" -gt "$KEEP_COUNT" ]; then
      local OLD_SQL OLD_PREFIX
      for OLD_SQL in "${EXISTING[@]:$KEEP_COUNT}"; do
        OLD_PREFIX="${OLD_SQL%.sql.gz}"
        rm -f "$OLD_SQL" "${OLD_SQL}.sha256" "${OLD_PREFIX}.pgsodium.key"
        PRUNED=$((PRUNED + 1))
      done
    fi
  fi

  local ELAPSED SIZE_HUMAN
  ELAPSED=$(($(date +%s) - START_TS))
  SIZE_HUMAN=$(du -sh "$FINAL_SQL" | cut -f1)

  if [ "$QUIET" = true ]; then
    printf '%s\n' "$FINAL_SQL"
  else
    subinfo "Archive : ${FINAL_SQL} (${SIZE_HUMAN}, ${ELAPSED}s)"
    [ "$KEY_SAVED" = true ] && subinfo "VaultKey: ${FINAL_KEY}"
    [ "$PRUNED" -gt 0 ] && subinfo "Pruned  : ${PRUNED} old backup(s) (retaining latest ${KEEP_COUNT})"
  fi
}
