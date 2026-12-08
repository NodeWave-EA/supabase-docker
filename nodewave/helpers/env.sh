#!/usr/bin/env bash
# Unified .env.clients generator, environment profile switcher (use), and key rotation.

sync_client_env_files() {
  local root="${1:-$REPO_ROOT}"
  local active_name=""

  (
    cd "$root"
    cmd_env --format env >.env.clients
    chmod 600 .env.clients

    if active_name=$(active_env_name); then
      cp -a .env.clients ".env.clients.${active_name}"
      chmod 600 ".env.clients.${active_name}"
    fi
  )
}

# --- Command: env -----------------------------------------------------------

cmd_env() {
  local FORMAT="env"
  local ENV_SELECT=""

  while [ $# -gt 0 ]; do
    case "$1" in
    --format)
      [ $# -ge 2 ] || die "--format requires a value (env|json)."
      FORMAT="$2"
      shift 2
      ;;
    --format=*)
      FORMAT="${1#*=}"
      shift
      ;;
    -e | --env)
      [ $# -ge 2 ] || die "$1 requires an environment name (e.g. development, production)."
      ENV_SELECT=$(normalize_env_name "$2")
      shift 2
      ;;
    --env=*)
      ENV_SELECT=$(normalize_env_name "${1#*=}")
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh env [--format env|json] [--env <name>]

Print unified, framework-agnostic client environment variables (API URL,
public/secret keys, JWT secret, Postgres URLs, S3 storage, and Studio credentials)
usable by any frontend, backend, mobile, or CLI client.
EOF
      return 0
      ;;
    *)
      die "Unknown option '$1' for env."
      ;;
    esac
  done

  local SOURCE_ENV=".env"
  if [ -n "$ENV_SELECT" ]; then
    SOURCE_ENV=".env.${ENV_SELECT}"
    [ -f "$SOURCE_ENV" ] || die "Environment file '${SOURCE_ENV}' not found."
  else
    require_env
  fi

  local PUBLIC_URL DOMAIN ANON_KEY SERVICE_ROLE_KEY PUBLISHABLE_KEY SECRET_KEY JWT_SECRET
  local PG_PASS PG_PORT POOLER_PORT POOLER_TENANT DB_HOST
  local S3_ID S3_SECRET S3_BUCKET S3_REGION DASH_USER DASH_PASS

  PUBLIC_URL=$(env_get "SUPABASE_PUBLIC_URL" "$SOURCE_ENV")
  DOMAIN=$(env_get "SUPABASE_DOMAIN" "$SOURCE_ENV")
  [ -z "$DOMAIN" ] && DOMAIN="localhost"
  ANON_KEY=$(env_get "ANON_KEY" "$SOURCE_ENV")
  SERVICE_ROLE_KEY=$(env_get "SERVICE_ROLE_KEY" "$SOURCE_ENV")
  PUBLISHABLE_KEY=$(env_get "SUPABASE_PUBLISHABLE_KEY" "$SOURCE_ENV")
  SECRET_KEY=$(env_get "SUPABASE_SECRET_KEY" "$SOURCE_ENV")
  JWT_SECRET=$(env_get "JWT_SECRET" "$SOURCE_ENV")

  PG_PASS=$(env_get "POSTGRES_PASSWORD" "$SOURCE_ENV")
  PG_PORT=$(env_get "POSTGRES_PORT" "$SOURCE_ENV")
  [ -z "$PG_PORT" ] && PG_PORT="5432"
  POOLER_PORT=$(env_get "POOLER_PROXY_PORT_TRANSACTION" "$SOURCE_ENV" | awk -F: '{print $NF}')
  [ -z "$POOLER_PORT" ] && POOLER_PORT="6543"
  POOLER_TENANT=$(env_get "POOLER_TENANT_ID" "$SOURCE_ENV")

  case "$DOMAIN" in
  localhost | 127.0.0.1 | *.localhost) DB_HOST="127.0.0.1" ;;
  *) DB_HOST="$DOMAIN" ;;
  esac

  local DIRECT_URL="postgresql://postgres:${PG_PASS}@${DB_HOST}:${PG_PORT}/postgres"
  local DATABASE_URL="postgresql://postgres.${POOLER_TENANT}:${PG_PASS}@${DB_HOST}:${POOLER_PORT}/postgres?pgbouncer=true"

  S3_ID=$(env_get "S3_PROTOCOL_ACCESS_KEY_ID" "$SOURCE_ENV")
  S3_SECRET=$(env_get "S3_PROTOCOL_ACCESS_KEY_SECRET" "$SOURCE_ENV")
  S3_BUCKET=$(env_get "GLOBAL_S3_BUCKET" "$SOURCE_ENV")
  S3_REGION=$(env_get "REGION" "$SOURCE_ENV")
  DASH_USER=$(env_get "DASHBOARD_USERNAME" "$SOURCE_ENV")
  DASH_PASS=$(env_get "DASHBOARD_PASSWORD" "$SOURCE_ENV")

  case "$FORMAT" in
  json)
    cat <<EOF
{
  "supabaseUrl": "${PUBLIC_URL}",
  "anonKey": "${ANON_KEY}",
  "serviceRoleKey": "${SERVICE_ROLE_KEY}",
  "publishableKey": "${PUBLISHABLE_KEY}",
  "secretKey": "${SECRET_KEY}",
  "jwtSecret": "${JWT_SECRET}",
  "databaseUrl": "${DATABASE_URL}",
  "directUrl": "${DIRECT_URL}",
  "s3": {
    "endpoint": "${PUBLIC_URL}/storage/v1/s3",
    "region": "${S3_REGION}",
    "accessKeyId": "${S3_ID}",
    "secretAccessKey": "${S3_SECRET}",
    "bucket": "${S3_BUCKET}"
  },
  "studio": {
    "url": "${PUBLIC_URL}",
    "username": "${DASH_USER}",
    "password": "${DASH_PASS}"
  }
}
EOF
    ;;
  env | all)
    cat <<EOF
# --- Core API & Auth Keys -------------------------------------------
SUPABASE_URL=${PUBLIC_URL}
SUPABASE_ANON_KEY=${ANON_KEY}
SUPABASE_PUBLISHABLE_KEY=${PUBLISHABLE_KEY}
SUPABASE_SERVICE_ROLE_KEY=${SERVICE_ROLE_KEY}
SUPABASE_SECRET_KEY=${SECRET_KEY}
SUPABASE_JWT_SECRET=${JWT_SECRET}

# --- Database & Connection Pooler -----------------------------------
DATABASE_URL="${DATABASE_URL}"
DIRECT_URL="${DIRECT_URL}"

# --- S3 Storage Protocol --------------------------------------------
S3_ENDPOINT=${PUBLIC_URL}/storage/v1/s3
S3_REGION=${S3_REGION}
S3_ACCESS_KEY_ID=${S3_ID}
S3_SECRET_ACCESS_KEY=${S3_SECRET}
S3_BUCKET=${S3_BUCKET}

# --- Supabase Studio Dashboard (Keep Private) -----------------------
STUDIO_URL=${PUBLIC_URL}
DASHBOARD_USERNAME=${DASH_USER}
DASHBOARD_PASSWORD=${DASH_PASS}
EOF
    ;;
  *)
    die "Unknown format '$FORMAT'. Expected: env | json"
    ;;
  esac
}

# --- Command: use (Environment Symlink Switcher) -----------------------------

cmd_use() {
  local TARGET_RAW=""
  local CREATE_IF_MISSING=false

  while [ $# -gt 0 ]; do
    case "$1" in
    --create)
      CREATE_IF_MISSING=true
      shift
      ;;
    -l | --list)
      TARGET_RAW="--list"
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh use [development|production|<name>] [OPTIONS]

Switch the active .env symlink to a target environment file (default: development)
and refresh .env.clients.

Options:
  -l, --list       List available .env.* profiles and show the active symlink target
      --create     Initialize .env.<name> from the current .env if it does not exist yet
  -y, --yes        Skip confirmation prompts and auto-approve actions
EOF
      return 0
      ;;
    -*)
      die "Unknown option '$1' for use. Run './nodewave/manage.sh use --help'."
      ;;
    *)
      TARGET_RAW="$1"
      shift
      ;;
    esac
  done

  ensure_git_excludes

  local PROFILES=()
  local f base name
  for f in .env.*; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    case "$base" in
    .env.example | .env.nodewave | .env.nodewave.* | .env.old | .env.clients | .env.clients.* | *.bak | *.backup.* | *.tmp.*)
      continue
      ;;
    esac
    name="${base#.env.}"
    PROFILES+=("$name")
  done

  local CURRENT_ACTIVE=""
  CURRENT_ACTIVE=$(active_env_name || true)

  if [ "$TARGET_RAW" = "--list" ] || [ -z "$TARGET_RAW" ]; then
    info "Available Environment Profiles"
    if [ "${#PROFILES[@]}" -eq 0 ]; then
      echo "    No named .env.<profile> files found yet."
      if [ -f .env ] && [ ! -L .env ]; then
        echo "    Current .env is a standalone file (not symlinked)."
      fi
    else
      for i in "${!PROFILES[@]}"; do
        local p="${PROFILES[$i]}"
        local mark=""
        [ "$p" = "$CURRENT_ACTIVE" ] && mark=" <-- active (.env -> .env.${p})"
        printf '    [%d] %-14s (.env.%s)%s\n' $((i + 1)) "$p" "$p" "$mark"
      done
    fi

    [ "$TARGET_RAW" = "--list" ] && return 0

    if [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
      TARGET_RAW="development"
    else
      echo ""
      printf "Enter number or environment name [development]: "
      read -r CHOICE
      [ -z "$CHOICE" ] && CHOICE="development"

      if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#PROFILES[@]}" ]; then
        TARGET_RAW="${PROFILES[$((CHOICE - 1))]}"
      else
        TARGET_RAW="$CHOICE"
      fi
    fi
  fi

  local ENV_NAME TARGET_FILE
  ENV_NAME=$(normalize_env_name "$TARGET_RAW")
  TARGET_FILE=".env.${ENV_NAME}"

  if [ -f .env ] && [ ! -L .env ]; then
    if [ ! -e "$TARGET_FILE" ]; then
      if confirm_action "Current .env is a standalone file. Move it to ${TARGET_FILE} and symlink .env -> ${TARGET_FILE}?" "y"; then
        mv .env "$TARGET_FILE"
        chmod 600 "$TARGET_FILE"
        ensure_nodewave_override_file "$ENV_NAME" "prompt"
        apply_nodewave_env_overrides "$TARGET_FILE" "$ENV_NAME"
        info "Migrated standalone .env -> ${TARGET_FILE}"
      else
        local bak=".env.backup.$(date -u +%Y%m%dT%H%M%SZ)"
        mv .env "$bak"
        warn "Backed up standalone .env to ${bak}"
      fi
    else
      local bak=".env.backup.$(date -u +%Y%m%dT%H%M%SZ)"
      mv .env "$bak"
      warn "Backed up standalone .env to ${bak}"
    fi
  fi

  if [ ! -f "$TARGET_FILE" ]; then
    local CLONE_SRC=""
    if [ -f .env ]; then
      CLONE_SRC=".env"
    elif [ "${#PROFILES[@]}" -gt 0 ]; then
      CLONE_SRC=".env.${PROFILES[0]}"
    fi

    if [ "$CREATE_IF_MISSING" = true ] && [ -n "$CLONE_SRC" ]; then
      cp -L "$CLONE_SRC" "$TARGET_FILE"
      chmod 600 "$TARGET_FILE"
      ensure_nodewave_override_file "$ENV_NAME" "prompt"
      apply_nodewave_env_overrides "$TARGET_FILE" "$ENV_NAME"
      info "Cloned ${CLONE_SRC} into ${TARGET_FILE}"
    elif [ "$AUTO_YES" = false ] && [ -t 0 ]; then
      warn "${TARGET_FILE} does not exist yet."
      printf "Create %s by: [1] Cloning %s, [2] Running fresh bootstrap, or [3] Cancel? [1/2/3]: " "$TARGET_FILE" "${CLONE_SRC:-existing env}"
      read -r CREATE_CHOICE
      case "$CREATE_CHOICE" in
      1)
        [ -n "$CLONE_SRC" ] || die "No existing .env.<profile> exists to clone from. Choose option [2] to bootstrap."
        cp -L "$CLONE_SRC" "$TARGET_FILE"
        chmod 600 "$TARGET_FILE"
        ensure_nodewave_override_file "$ENV_NAME" "prompt"
        apply_nodewave_env_overrides "$TARGET_FILE" "$ENV_NAME"
        info "Cloned ${CLONE_SRC} -> ${TARGET_FILE} (review domain, ports & secrets in ${TARGET_FILE})."
        ;;
      2)
        cmd_bootstrap --env "$ENV_NAME"
        return 0
        ;;
      *)
        die "Aborted."
        ;;
      esac
    else
      die "${TARGET_FILE} does not exist. Run './nodewave/manage.sh bootstrap --env ${ENV_NAME}' or pass --create."
    fi
  fi

  ln -sfn "$TARGET_FILE" .env
  sync_client_env_files

  local PUB_URL
  PUB_URL=$(env_get "SUPABASE_PUBLIC_URL" ".env")
  info "Switched active environment: .env -> ${TARGET_FILE} (${PUB_URL:-no URL set})"
  echo "    Refreshed .env.clients and .env.clients.${ENV_NAME}"

  if confirm_action "Restart Supabase containers now to apply ${TARGET_FILE}?" "n"; then
    sh run.sh start
  else
    echo "    Run './nodewave/manage.sh start' to apply changes to containers."
  fi
}

# --- Command: apply-overrides (Re-apply .env.nodewave in place) ---------------

cmd_apply_overrides() {
  local ENV_SELECT=""
  local RESTART_PREF=""

  while [ $# -gt 0 ]; do
    case "$1" in
    -e | --env)
      [ $# -ge 2 ] || die "$1 requires an environment name (e.g. development, production)."
      ENV_SELECT=$(normalize_env_name "$2")
      shift 2
      ;;
    --env=*)
      ENV_SELECT=$(normalize_env_name "${1#*=}")
      shift
      ;;
    --restart)
      RESTART_PREF="yes"
      shift
      ;;
    --no-restart)
      RESTART_PREF="no"
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh apply-overrides [--env <name>] [--restart | --no-restart] [-y|--yes]

Create .env.nodewave from template if missing, re-apply KEY=VALUE overrides from
.env.nodewave (and .env.nodewave.<profile> if present) in place onto the active .env
(or specified .env.<name>), refresh .env.clients, and optionally restart containers.
EOF
      return 0
      ;;
    *)
      die "Unknown option '$1' for apply-overrides."
      ;;
    esac
  done

  local TARGET_FILE=".env"
  local PROFILE_NAME=""

  if [ -n "$ENV_SELECT" ]; then
    PROFILE_NAME="$ENV_SELECT"
    TARGET_FILE=".env.${PROFILE_NAME}"
    [ -f "$TARGET_FILE" ] || die "Environment file '${TARGET_FILE}' not found."
  else
    require_env
    PROFILE_NAME=$(active_env_name || true)
  fi

  ensure_git_excludes
  ensure_nodewave_override_file "$PROFILE_NAME" "prompt"

  local HAS_OVERRIDE=false
  [ -f .env.nodewave ] && HAS_OVERRIDE=true
  [ -n "$PROFILE_NAME" ] && [ -f ".env.nodewave.${PROFILE_NAME}" ] && HAS_OVERRIDE=true

  if [ "$HAS_OVERRIDE" = false ]; then
    warn "No .env.nodewave${PROFILE_NAME:+ or .env.nodewave.${PROFILE_NAME}} file found; nothing to apply."
    return 0
  fi

  info "Applying Nodewave Overrides to $(resolve_env_file "$TARGET_FILE")"
  apply_nodewave_env_overrides "$TARGET_FILE" "$PROFILE_NAME"

  if [ -f .env ]; then
    sync_client_env_files
    ok "Refreshed .env.clients"
  fi

  if [ "$RESTART_PREF" = "yes" ]; then
    sh run.sh restart
  elif [ "$RESTART_PREF" != "no" ] && confirm_action "Restart Supabase containers now to apply updated .env?" "n"; then
    sh run.sh restart
  else
    echo "    Run './nodewave/manage.sh restart' to apply changes to containers."
  fi
}

# --- Command: rotate-keys ---------------------------------------------------

cmd_rotate_keys() {
  require_env
  local MODE=""

  while [ $# -gt 0 ]; do
    case "$1" in
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh rotate-keys [--api | --auth | --db | --all] [-y|--yes]
  --api   Rotate SUPABASE_PUBLISHABLE_KEY & SUPABASE_SECRET_KEY
  --auth  Regenerate ES256 JWT_KEYS/JWT_JWKS & opaque API keys
  --db    Rotate internal Postgres role passwords & update active .env
  --all   Rotate auth keys, API keys, and DB passwords
EOF
      return 0
      ;;
    *)
      MODE="$1"
      shift
      ;;
    esac
  done

  if [ -z "$MODE" ]; then
    if [ "$AUTO_YES" = false ] && [ -t 0 ]; then
      info "Select Keys to Rotate"
      printf '    [1] --api   Rotate opaque API keys (SUPABASE_PUBLISHABLE_KEY & SUPABASE_SECRET_KEY)\n'
      printf '    [2] --auth  Regenerate ES256 JWT_KEYS/JWT_JWKS & opaque API keys\n'
      printf '    [3] --db    Rotate internal Postgres role passwords\n'
      printf '    [4] --all   Rotate auth keys, API keys, and DB passwords\n'
      printf '    Choice [1-4] [1]: '
      local rot_sel
      read -r rot_sel
      case "$rot_sel" in
      "" | 1 | api | --api) MODE="--api" ;;
      2 | auth | --auth) MODE="--auth" ;;
      3 | db | --db) MODE="--db" ;;
      4 | all | --all) MODE="--all" ;;
      *) MODE="$rot_sel" ;;
      esac
    else
      MODE="--api"
    fi
  fi

  confirm_action "Proceed with key rotation (${MODE}) on active .env?" "n" || die "Key rotation cancelled."

  case "$MODE" in
  --api | api)
    info "Rotating opaque API keys (SUPABASE_PUBLISHABLE_KEY & SUPABASE_SECRET_KEY)"
    run_upstream_env_mutator sh ./utils/rotate-new-api-keys.sh --update-env
    ;;
  --auth | auth)
    info "Rotating asymmetric ES256 JWKS & opaque API keys"
    run_upstream_env_mutator sh ./utils/add-new-auth-keys.sh --update-env
    git checkout -- docker-compose.yml 2>/dev/null || true
    ;;
  --db | db)
    info "Rotating Postgres role passwords"
    run_upstream_env_mutator sh ./utils/db-passwd.sh
    ;;
  --all | all)
    info "Rotating asymmetric auth keys, opaque API keys, and DB passwords"
    run_upstream_env_mutator sh ./utils/add-new-auth-keys.sh --update-env
    git checkout -- docker-compose.yml 2>/dev/null || true
    run_upstream_env_mutator sh ./utils/db-passwd.sh
    ;;
  *)
    die "Unknown option '$MODE' for rotate-keys."
    ;;
  esac

  sync_client_env_files
  echo "Updated .env.clients."
  if confirm_action "Restart Supabase containers now to apply rotated keys?" "n"; then
    sh run.sh restart
  else
    echo "Run './nodewave/manage.sh restart' to apply changes to containers."
  fi
}
