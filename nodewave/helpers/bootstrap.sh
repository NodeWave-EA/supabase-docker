#!/usr/bin/env bash
# First-clone bootstrap helper for Nodewave Supabase instances.

cmd_bootstrap() {
  local DOMAIN=""
  local PROJECT_NAME=""
  local ENV_PROFILE=""
  local ENV_EXPLICIT=false
  local PORT_OFFSET=0
  local SITE_URL_OVERRIDE=""
  local CADDY_MODE="auto" # auto | enabled | disabled
  local LOCAL_MODE=false
  local FORCE=false
  local SKIP_AUTH_KEYS=false
  local PROFILES_EXPLICIT=false
  local INIT_NODEWAVE_ENV=false
  local EXTRA_PROFILES=()

  while [ $# -gt 0 ]; do
    case "$1" in
    -e | --env)
      [ $# -ge 2 ] || die "$1 requires a value (e.g. development, production)."
      ENV_PROFILE=$(normalize_env_name "$2")
      ENV_EXPLICIT=true
      shift 2
      ;;
    --env=*)
      ENV_PROFILE=$(normalize_env_name "${1#*=}")
      ENV_EXPLICIT=true
      shift
      ;;
    --standalone)
      ENV_PROFILE=""
      ENV_EXPLICIT=true
      shift
      ;;
    --init-nodewave)
      INIT_NODEWAVE_ENV=true
      shift
      ;;
    -d | --domain)
      [ $# -ge 2 ] || die "$1 requires a value."
      DOMAIN="$2"
      shift 2
      ;;
    --domain=*)
      DOMAIN="${1#*=}"
      shift
      ;;
    --local)
      LOCAL_MODE=true
      DOMAIN="localhost"
      CADDY_MODE="disabled"
      shift
      ;;
    -p | --project-name)
      [ $# -ge 2 ] || die "$1 requires a value."
      PROJECT_NAME="$2"
      shift 2
      ;;
    --project-name=*)
      PROJECT_NAME="${1#*=}"
      shift
      ;;
    -o | --port-offset)
      [ $# -ge 2 ] || die "$1 requires a value."
      PORT_OFFSET="$2"
      shift 2
      ;;
    --port-offset=*)
      PORT_OFFSET="${1#*=}"
      shift
      ;;
    --site-url)
      [ $# -ge 2 ] || die "$1 requires a value."
      SITE_URL_OVERRIDE="$2"
      shift 2
      ;;
    --pg17)
      EXTRA_PROFILES+=("docker-compose.pg17.yml")
      PROFILES_EXPLICIT=true
      shift
      ;;
    --s3)
      EXTRA_PROFILES+=("docker-compose.s3.yml")
      PROFILES_EXPLICIT=true
      shift
      ;;
    --rustfs)
      EXTRA_PROFILES+=("docker-compose.rustfs.yml")
      PROFILES_EXPLICIT=true
      shift
      ;;
    --kong)
      EXTRA_PROFILES+=("docker-compose.kong.yml")
      PROFILES_EXPLICIT=true
      shift
      ;;
    --logs)
      EXTRA_PROFILES+=("docker-compose.logs.yml")
      PROFILES_EXPLICIT=true
      shift
      ;;
    --no-caddy)
      CADDY_MODE="disabled"
      shift
      ;;
    --with-caddy)
      CADDY_MODE="enabled"
      shift
      ;;
    --skip-auth-keys)
      SKIP_AUTH_KEYS=true
      shift
      ;;
    -f | --force)
      FORCE=true
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh bootstrap [OPTIONS]

First-clone setup for a Nodewave Supabase instance:
  1. Initializes .env.<env> (default: development) and symlinks .env -> .env.<env>
  2. Initializes .env.nodewave.<env> (if missing), symlinks .env.nodewave -> .env.nodewave.<env>, & applies overrides
  3. Generates JWT_SECRET, ANON_KEY, SERVICE_ROLE_KEY, DB & Dashboard passwords
  4. Generates ES256 asymmetric keypair (JWT_KEYS/JWT_JWKS) & opaque API keys
  5. Configures ports, Compose overlays, and per-instance container isolation
  6. Saves & prints unified client credentials (.env.clients)

Options:
  -e, --env <name>              Create .env.<name> (default: development) and symlink .env & .env.nodewave
      --standalone              Write directly to .env and .env.nodewave without symlinks
      --init-nodewave           Create .env.nodewave.<name> from .env.nodewave.example if not present
      --local                   Configure for local development (http://localhost:8000, no Caddy)
  -d, --domain <domain>         Public domain (e.g. alpha.nodewave.net or localhost)
  -p, --project-name <name>     Compose project & container prefix (e.g. supabase-alpha)
  -o, --port-offset <number>    Offset added to default host ports (default: 0)
      --site-url <url>          App URL for auth redirects (default: http://localhost:3000 or https://<domain>)
      --pg17                    Include Postgres 17 override
      --s3                      Include MinIO S3 storage override
      --rustfs                  Include RustFS S3 storage override
      --kong                    Use Kong API gateway instead of default Envoy
      --logs                    Include Logflare/Vector analytics override
      --no-caddy                Disable bundled Caddy TLS proxy
      --with-caddy              Force-enable bundled Caddy TLS proxy
      --skip-auth-keys          Skip asymmetric ES256 & opaque API key generation
  -f, --force                   Back up existing .env file and re-bootstrap
  -y, --yes                     Skip all interactive prompts and accept defaults
EOF
      return 0
      ;;
    *)
      die "Unknown bootstrap option '$1'. Run './nodewave/manage.sh bootstrap --help'."
      ;;
    esac
  done

  command -v openssl >/dev/null 2>&1 || die "openssl is required."
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."

  [[ "$PORT_OFFSET" =~ ^[0-9]+$ ]] || die "--port-offset must be a non-negative integer."

  local GW_HTTP_PORT=$((8000 + PORT_OFFSET))
  local GW_HTTPS_PORT=$((8443 + PORT_OFFSET))
  local PG_PORT=$((5432 + PORT_OFFSET))
  local POOLER_TX_PORT=$((6543 + PORT_OFFSET))
  [ "$GW_HTTPS_PORT" -le 65535 ] || die "--port-offset $PORT_OFFSET exceeds max TCP port 65535."

  # Interactive environment profile prompt when --env was not passed (defaults to development)
  if [ "$ENV_EXPLICIT" = false ]; then
    local default_prof="development"
    active_env_name >/dev/null 2>&1 && default_prof=$(active_env_name)

    if [ "$AUTO_YES" = false ] && [ -t 0 ]; then
      info "Environment Profile"
      printf '    [1] development (.env -> .env.development, .env.nodewave -> .env.nodewave.development) [default]\n'
      printf '    [2] production  (.env -> .env.production,  .env.nodewave -> .env.nodewave.production)\n'
      printf '    [3] standalone  (.env & .env.nodewave directly)\n'
      printf '    Choice [1/2/3] or custom name [%s]: ' "$default_prof"
      local env_choice
      read -r env_choice
      case "$env_choice" in
      "") ENV_PROFILE="$default_prof" ;;
      1) ENV_PROFILE="development" ;;
      2) ENV_PROFILE="production" ;;
      3 | standalone) ENV_PROFILE="" ;;
      *) ENV_PROFILE=$(normalize_env_name "$env_choice") ;;
      esac
    else
      ENV_PROFILE="development"
    fi
  fi

  local TARGET_OV_FILE=".env.nodewave"
  [ -n "$ENV_PROFILE" ] && TARGET_OV_FILE=".env.nodewave.${ENV_PROFILE}"

  # Prompt to initialize .env.nodewave.<profile> and symlink .env.nodewave -> .env.nodewave.<profile>
  info "Nodewave Configuration (${TARGET_OV_FILE})"
  if [ "$INIT_NODEWAVE_ENV" = true ]; then
    ensure_nodewave_override_file "$ENV_PROFILE" "force" "true"
  else
    ensure_nodewave_override_file "$ENV_PROFILE" "prompt" "true"
  fi
  if [ -f "$TARGET_OV_FILE" ] && [ "$AUTO_YES" = false ] && [ -t 0 ]; then
    if confirm_action "Open ${TARGET_OV_FILE} in editor (${EDITOR:-nano}) to review/edit overrides before generating .env?" "n"; then
      "${EDITOR:-nano}" "$TARGET_OV_FILE"
    fi
  fi

  # Resolve domain
  if [ -z "$DOMAIN" ]; then
    if [ "$ENV_PROFILE" = "development" ] || [ "$ENV_PROFILE" = "local" ]; then
      if [ "$AUTO_YES" = false ] && [ -t 0 ]; then
        printf "Enter domain [localhost]: "
        read -r DOMAIN
      fi
      [ -z "$DOMAIN" ] && DOMAIN="localhost"
    elif [ "$AUTO_YES" = true ]; then
      die "--domain or --local is required when using --yes for '${ENV_PROFILE:-standalone}' profile."
    else
      printf "Enter domain (leave blank or enter 'localhost' for local dev): "
      read -r DOMAIN
      [ -z "$DOMAIN" ] && DOMAIN="localhost"
    fi
  fi

  case "$DOMAIN" in
  localhost | 127.0.0.1 | *.localhost)
    LOCAL_MODE=true
    [ "$CADDY_MODE" = "auto" ] && CADDY_MODE="disabled"
    ;;
  esac

  # Resolve Caddy mode
  local USE_CADDY=true
  case "$CADDY_MODE" in
  enabled) USE_CADDY=true ;;
  disabled) USE_CADDY=false ;;
  auto) [ "$PORT_OFFSET" -gt 0 ] && USE_CADDY=false || USE_CADDY=true ;;
  esac

  # Resolve project name
  local MULTI_INSTANCE=false
  if [ "$PORT_OFFSET" -gt 0 ] || [ -n "$PROJECT_NAME" ]; then
    MULTI_INSTANCE=true
  fi

  if [ -z "$PROJECT_NAME" ]; then
    if [ "$PORT_OFFSET" -gt 0 ]; then
      local sanitized
      sanitized=$(printf "%s" "$DOMAIN" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/-\+/-/g; s/^-//; s/-$//')
      PROJECT_NAME="supabase-${sanitized}"
    else
      PROJECT_NAME="supabase"
    fi
  fi

  [[ "$PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "Invalid --project-name '$PROJECT_NAME'."

  # Pre-flight port check BEFORE touching any existing .env files
  if command -v ss >/dev/null 2>&1; then
    local listening
    listening=$(ss -tlnH 2>/dev/null | awk '{print $4}' || true)
    for p in "$GW_HTTP_PORT" "$GW_HTTPS_PORT" "$PG_PORT" "$POOLER_TX_PORT"; do
      if printf "%s\n" "$listening" | grep -Eq "(:|\])${p}$"; then
        die "Host port ${p} is already in use. Stop running containers first ('./nodewave/manage.sh stop') or re-run with a higher --port-offset."
      fi
    done
  fi

  # Interactive overlay selection when not explicitly passed via CLI flags
  if [ "$PROFILES_EXPLICIT" = false ] && [ "$AUTO_YES" = false ] && [ -t 0 ]; then
    local avail_overlays=()
    local ov
    for ov in docker-compose.*.yml; do
      [ -f "$ov" ] || continue
      case "$ov" in
      docker-compose.nodewave.yml | docker-compose.*.nodewave.yml | docker-compose.caddy.yml | docker-compose.instance.yml)
        continue
        ;;
      esac
      avail_overlays+=("$ov")
    done

    if [ "${#avail_overlays[@]}" -gt 0 ]; then
      info "Optional Compose Overlays"
      for i in "${!avail_overlays[@]}"; do
        printf '    [%2d] %s\n' $((i + 1)) "${avail_overlays[$i]}"
      done
      printf '    Select overlays to enable (comma-separated numbers, or Enter for none): '
      local ov_sel
      read -r ov_sel
      if [ -n "$ov_sel" ]; then
        local IFS=','
        for tok in $ov_sel; do
          tok=$(printf '%s' "$tok" | tr -d ' ')
          if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#avail_overlays[@]}" ]; then
            EXTRA_PROFILES+=("${avail_overlays[$((tok - 1))]}")
          else
            warn "Ignoring invalid overlay selection '${tok}'"
          fi
        done
      fi
    fi
  fi

  local TARGET_FILE=".env"
  [ -n "$ENV_PROFILE" ] && TARGET_FILE=".env.${ENV_PROFILE}"

  if [ -f "$TARGET_FILE" ]; then
    if [ "$FORCE" = true ] || confirm_action "${TARGET_FILE} already exists. Back it up and re-bootstrap?" "n"; then
      local bak="${TARGET_FILE}.backup.$(date -u +%Y%m%dT%H%M%SZ)"
      cp -L "$TARGET_FILE" "$bak" 2>/dev/null || true
      rm -f "$TARGET_FILE"
      warn "Existing ${TARGET_FILE} backed up to ${bak}"
    else
      die "Aborted. Pass --force or --yes to back up and overwrite ${TARGET_FILE}."
    fi
  elif [ -L "$TARGET_FILE" ]; then
    rm -f "$TARGET_FILE"
  fi

  # Protect an existing non-symlink .env when bootstrapping a new named profile
  if [ -n "$ENV_PROFILE" ] && [ -f .env ] && [ ! -L .env ]; then
    local legacy_bak=".env.backup.$(date -u +%Y%m%dT%H%M%SZ)"
    mv .env "$legacy_bak"
    warn "Moved existing standalone .env to ${legacy_bak} before symlinking .env -> ${TARGET_FILE}"
  fi

  info "Initializing ${TARGET_FILE} from .env.example"
  cp .env.example "$TARGET_FILE"
  chmod 600 "$TARGET_FILE"

  if [ -n "$ENV_PROFILE" ]; then
    ln -sfn "$TARGET_FILE" .env
    subinfo "Linked .env -> ${TARGET_FILE}"
  fi

  # Apply Nodewave overrides in place before secret & instance generation
  if [ -f "$TARGET_OV_FILE" ] || [ -f .env.nodewave ]; then
    info "Applying ${TARGET_OV_FILE} overrides in place"
    apply_nodewave_env_overrides "$TARGET_FILE" "$ENV_PROFILE"
  fi

  local PUBLIC_URL SITE_URL_VAL
  if [ "$LOCAL_MODE" = true ]; then
    PUBLIC_URL="http://${DOMAIN}:${GW_HTTP_PORT}"
    SITE_URL_VAL="${SITE_URL_OVERRIDE:-http://localhost:3000}"
  else
    PUBLIC_URL="https://${DOMAIN}"
    SITE_URL_VAL="${SITE_URL_OVERRIDE:-https://${DOMAIN}}"
  fi

  env_set "SUPABASE_DOMAIN" "$DOMAIN"
  env_set "PROXY_DOMAIN" "$DOMAIN"
  env_set "SUPABASE_PUBLIC_URL" "$PUBLIC_URL"
  env_set "API_EXTERNAL_URL" "$PUBLIC_URL"
  env_set "SITE_URL" "$SITE_URL_VAL"

  info "Generating legacy symmetric secrets & passwords (utils/generate-keys.sh)"
  run_upstream_env_mutator sh ./utils/generate-keys.sh --update-env >/dev/null

  if [ "$SKIP_AUTH_KEYS" = false ]; then
    info "Generating asymmetric ES256 JWKS & opaque API keys (utils/add-new-auth-keys.sh)"
    run_upstream_env_mutator sh ./utils/add-new-auth-keys.sh --update-env >/dev/null
    if git ls-files --error-unmatch docker-compose.yml >/dev/null 2>&1; then
      git checkout -- docker-compose.yml 2>/dev/null || true
    fi
  fi

  # Assemble COMPOSE_FILE chain (all optional overlays precede *.nodewave.yml)
  local COMPOSE_CHAIN="docker-compose.yml"
  for extra in "${EXTRA_PROFILES[@]}"; do
    [ -f "$extra" ] || die "Requested compose file '$extra' not found."
    COMPOSE_CHAIN="${COMPOSE_CHAIN}:${extra}"
  done

  if [ "$USE_CADDY" = true ]; then
    COMPOSE_CHAIN="${COMPOSE_CHAIN}:docker-compose.caddy.yml"
  fi

  [ -f docker-compose.nodewave.yml ] && COMPOSE_CHAIN="${COMPOSE_CHAIN}:docker-compose.nodewave.yml"
  if [ "$USE_CADDY" = true ] && [ -f docker-compose.caddy.nodewave.yml ]; then
    COMPOSE_CHAIN="${COMPOSE_CHAIN}:docker-compose.caddy.nodewave.yml"
  fi

  # Per-instance container_name isolation when running multiple instances
  if [ "$MULTI_INSTANCE" = true ]; then
    local INSTANCE_OVERRIDE="docker-compose.instance.yml"
    local SERVICES
    SERVICES=$(COMPOSE_FILE="$COMPOSE_CHAIN" docker compose config --services 2>/dev/null ||
      awk '/^services:/{in_svc=1; next} in_svc && /^[^[:space:]]/{in_svc=0} in_svc && /^  [a-zA-Z0-9_-]+:/{sub(/^  /,""); sub(/:.*/,""); print}' docker-compose.yml)

    {
      echo "# Auto-generated by nodewave/manage.sh for project '${PROJECT_NAME}'"
      echo "services:"
      for svc in $SERVICES; do
        echo "  ${svc}:"
        echo "    container_name: \${COMPOSE_PROJECT_NAME}-${svc}"
      done
    } >"$INSTANCE_OVERRIDE"

    COMPOSE_CHAIN="${COMPOSE_CHAIN}:${INSTANCE_OVERRIDE}"
  fi

  ensure_git_excludes

  # Write final instance & port configuration
  env_set "COMPOSE_PROJECT_NAME" "$PROJECT_NAME"
  env_set "COMPOSE_FILE" "$COMPOSE_CHAIN"
  env_set "API_GW_HTTP_PORT" "127.0.0.1:${GW_HTTP_PORT}"
  env_set "KONG_HTTP_PORT" "127.0.0.1:${GW_HTTP_PORT}"
  env_set "KONG_HTTPS_PORT" "127.0.0.1:${GW_HTTPS_PORT}"
  env_set "POSTGRES_PORT" "${PG_PORT}"
  env_set "POOLER_PROXY_PORT_TRANSACTION" "127.0.0.1:${POOLER_TX_PORT}"

  # Re-apply .env.nodewave.<profile> so explicit Nodewave overrides take final precedence
  if [ -f "$TARGET_OV_FILE" ] || [ -f .env.nodewave ]; then
    apply_nodewave_env_overrides "$TARGET_FILE" "$ENV_PROFILE" >/dev/null
  fi

  local UPSTREAM_TAG="unknown"
  if [ -f .upstream-version ]; then
    UPSTREAM_TAG=$(tr -d '[:space:]' <.upstream-version)
    printf "ref=%s\n" "$UPSTREAM_TAG" >.supabase-version
  fi

  sync_client_env_files

  local ACTIVE_LABEL=".env"
  [ -n "$ENV_PROFILE" ] && ACTIVE_LABEL=".env -> ${TARGET_FILE}"
  local OVERRIDE_LABEL=".env.nodewave"
  [ -n "$ENV_PROFILE" ] && [ -L .env.nodewave ] && OVERRIDE_LABEL=".env.nodewave -> $(readlink .env.nodewave)"

  cat <<EOF

====================================================================
Nodewave Supabase Bootstrap Complete
====================================================================
Active Env    : ${ACTIVE_LABEL}
Nodewave Env  : ${OVERRIDE_LABEL}
Project Name  : ${PROJECT_NAME}
Upstream Tag  : ${UPSTREAM_TAG}
Public URL    : ${PUBLIC_URL}
Site URL      : ${SITE_URL_VAL}
Gateway HTTP  : 127.0.0.1:${GW_HTTP_PORT}
Postgres Port : ${PG_PORT}
Pooler (Tx)   : 127.0.0.1:${POOLER_TX_PORT}
Bundled Caddy : ${USE_CADDY}
Client Keys   : Saved to .env.clients (git-ignored)
====================================================================
EOF

  cmd_env --format env

  if confirm_action "Start Supabase containers now?" "n"; then
    sh run.sh start
  else
    echo "Skipped start. Run './nodewave/manage.sh start' when ready."
  fi
}
