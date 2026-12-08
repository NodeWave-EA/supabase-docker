#!/usr/bin/env bash
# Interactive version & Git submodule upgrader for Nodewave Supabase.

_upg_format_bytes() {
  awk -v b="$1" 'BEGIN {
    if (b >= 1073741824) printf "%.2f GB", b / 1073741824;
    else if (b >= 1048576) printf "%.1f MB", b / 1048576;
    else if (b >= 1024) printf "%.1f KB", b / 1024;
    else printf "%d B", b;
  }'
}

_upg_image_repo() {
  local ref="${1%%@*}"
  local last_part="${ref##*/}"
  if [[ "$last_part" == *:* ]]; then
    printf '%s\n' "${ref%:*}"
  else
    printf '%s\n' "$ref"
  fi
}

_upg_image_tag() {
  local ref="${1%%@*}"
  local last_part="${ref##*/}"
  if [[ "$last_part" == *:* ]]; then
    printf '%s\n' "${last_part#*:}"
  else
    printf 'latest\n'
  fi
}

_upg_query_remote_image_sizes() {
  [ $# -eq 0 ] && return 0

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$@" <<'PYEOF'
import concurrent.futures
import json
import os
import platform
import subprocess
import sys

refs = sys.argv[1:]
machine = platform.machine().lower()
arch_map = {
    "x86_64": "amd64",
    "amd64": "amd64",
    "aarch64": "arm64",
    "arm64": "arm64",
    "armv7l": "arm",
}
target_arch = arch_map.get(machine, machine)

env = os.environ.copy()
env["DOCKER_CLI_EXPERIMENTAL"] = "enabled"

def split_repo(ref: str) -> str:
    no_digest = ref.split("@", 1)[0]
    last_slash = no_digest.rfind("/")
    last_colon = no_digest.rfind(":")
    if last_colon > last_slash:
        return no_digest[:last_colon]
    return no_digest

def fetch_manifest_json(target: str):
    cmds = [
        ["docker", "manifest", "inspect", target],
        ["docker", "buildx", "imagetools", "inspect", "--raw", target],
    ]
    for cmd in cmds:
        try:
            proc = subprocess.run(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                env=env,
                timeout=12,
                text=True,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                return json.loads(proc.stdout)
        except Exception:
            pass
    return None

def get_image_size(ref: str) -> int:
    data = fetch_manifest_json(ref)
    if not isinstance(data, dict):
        return -1
    if "layers" in data:
        cfg_size = data.get("config", {}).get("size", 0) or 0
        layers_size = sum((layer.get("size", 0) or 0) for layer in data.get("layers", []))
        total = int(cfg_size) + int(layers_size)
        return total if total > 0 else -1
    if "manifests" in data:
        chosen_digest = None
        fallback_digest = None
        for m in data.get("manifests", []):
            plat = m.get("platform") or {}
            p_os = plat.get("os", "")
            p_arch = plat.get("architecture", "")
            digest = m.get("digest")
            if not digest or p_os == "unknown" or p_arch == "unknown":
                continue
            if fallback_digest is None:
                fallback_digest = digest
            if p_os == "linux" and p_arch == target_arch:
                chosen_digest = digest
                break
        digest = chosen_digest or fallback_digest
        if not digest:
            return -1
        repo = split_repo(ref)
        sub = fetch_manifest_json(f"{repo}@{digest}")
        if isinstance(sub, dict) and "layers" in sub:
            cfg_size = sub.get("config", {}).get("size", 0) or 0
            layers_size = sum((layer.get("size", 0) or 0) for layer in sub.get("layers", []))
            total = int(cfg_size) + int(layers_size)
            return total if total > 0 else -1
    return -1

with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
    results = list(pool.map(get_image_size, refs))

for ref, sz in zip(refs, results):
    print(f"{ref}|{sz}")
PYEOF
  else
    for ref in "$@"; do
      printf '%s|-1\n' "$ref"
    done
  fi
}

_upg_discover_env_files() {
  local root="$1"
  local f base
  for f in "${root}/.env" "${root}"/.env.*; do
    [ -f "$f" ] || continue
    [ -L "$f" ] && continue
    base=$(basename "$f")
    case "$base" in
    .env.example | .env.nodewave.example | .env.old | .env.clients | .env.clients.* | *.bak | *.backup.* | *.tmp.* | *.upgrade-tmp)
      continue
      ;;
    esac
    printf '%s\n' "$f"
  done
}

cmd_upgrade() {
  local SUPABASE_ROOT="$REPO_ROOT"
  local IS_SUBMODULE=false
  local PARENT_ROOT=""
  local SUBMODULE_REL=""

  local SUPER_TREE
  SUPER_TREE=$(git -C "$SUPABASE_ROOT" rev-parse --show-superproject-working-tree 2>/dev/null || true)
  if [ -n "$SUPER_TREE" ]; then
    IS_SUBMODULE=true
    PARENT_ROOT="$(cd "$SUPER_TREE" && pwd)"
    if command -v python3 >/dev/null 2>&1; then
      SUBMODULE_REL=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$SUPABASE_ROOT" "$PARENT_ROOT")
    else
      SUBMODULE_REL="${SUPABASE_ROOT#"$PARENT_ROOT"/}"
    fi
  fi

  local STATE_FILE="${SUPABASE_ROOT}/.nodewave-upgrade-state"

  local TARGET_VERSION=""
  local CHANNEL_PREF=""
  local COMPOSE_FILES_ARG="${NODEWAVE_COMPOSE_FILE:-}"
  local IMAGE_CLEANUP_MODE=""
  local SKIP_BACKUP=false
  local SKIP_ENV_SYNC=false
  local PULL_PREF=""
  local SKIP_RESTART=false
  local AUTO_COMMIT=""
  local AUTO_PUSH=""
  local COMMIT_MSG=""
  local DRY_RUN=false
  local DO_ROLLBACK=false

  while [ $# -gt 0 ]; do
    case "$1" in
    -v | --version)
      [ $# -ge 2 ] || die "$1 requires a value."
      TARGET_VERSION="$2"
      shift 2
      ;;
    --version=*)
      TARGET_VERSION="${1#*=}"
      shift
      ;;
    --channel)
      [ $# -ge 2 ] || die "$1 requires a value."
      CHANNEL_PREF="$2"
      shift 2
      ;;
    --channel=*)
      CHANNEL_PREF="${1#*=}"
      shift
      ;;
    -f | --compose-file)
      [ $# -ge 2 ] || die "$1 requires a value."
      COMPOSE_FILES_ARG="$2"
      shift 2
      ;;
    --compose-file=*)
      COMPOSE_FILES_ARG="${1#*=}"
      shift
      ;;
    --prune-images)
      [ $# -ge 2 ] || die "$1 requires a value."
      IMAGE_CLEANUP_MODE="$2"
      shift 2
      ;;
    --prune-images=*)
      IMAGE_CLEANUP_MODE="${1#*=}"
      shift
      ;;
    --skip-image-cleanup)
      IMAGE_CLEANUP_MODE="skip"
      shift
      ;;
    --skip-backup)
      SKIP_BACKUP=true
      shift
      ;;
    --skip-env-sync)
      SKIP_ENV_SYNC=true
      shift
      ;;
    --pull)
      PULL_PREF="yes"
      shift
      ;;
    --skip-pull)
      PULL_PREF="no"
      shift
      ;;
    --skip-restart)
      SKIP_RESTART=true
      shift
      ;;
    --commit)
      AUTO_COMMIT="yes"
      shift
      ;;
    --no-commit)
      AUTO_COMMIT="no"
      shift
      ;;
    --commit-msg)
      [ $# -ge 2 ] || die "$1 requires a value."
      COMMIT_MSG="$2"
      shift 2
      ;;
    --push)
      AUTO_PUSH="yes"
      shift
      ;;
    --rollback)
      DO_ROLLBACK=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh upgrade [VERSION] [OPTIONS]

Interactive upgrade assistant for Nodewave Supabase (standalone or Git submodule).

Arguments:
  VERSION                       Target version or ref (e.g. v0.8.5, 0.8.5, release/v0.8.5, main)
                                If omitted, opens an interactive version selector.

Options:
  -v, --version <ref>           Target version, tag, or branch
      --channel <release|tag>   Prefer mutable 'release/vX.Y.Z' branch or immutable 'vX.Y.Z' tag
  -f, --compose-file <files>    Colon-separated compose file(s) (auto-detected if omitted)
      --prune-images <mode>     Previous-version image cleanup: all | select | dangling | skip
      --skip-image-cleanup      Alias for --prune-images skip
      --skip-backup             Skip pre-upgrade database and .env backup
      --skip-env-sync           Skip checking for new keys in .env.example
      --pull                    Automatically pull container images without prompting
      --skip-pull               Skip 'docker compose pull'
      --skip-restart            Update git checkout & .env files only without starting containers
      --commit                  Automatically commit submodule update in parent repo
      --no-commit               Do not commit submodule update in parent repo
      --commit-msg <message>    Custom commit message for parent repository
      --push                    Automatically push parent repo commit after committing
      --rollback                Roll back to the previous pre-upgrade state
      --dry-run                 Preview upgrade steps without modifying files or containers
  -y, --yes                     Non-interactive mode (uses safe defaults)
  -h, --help                    Show this help message
EOF
      return 0
      ;;
    -*)
      die "Unknown option '$1' for upgrade. Run './nodewave/manage.sh upgrade --help'."
      ;;
    *)
      if [ -z "$TARGET_VERSION" ]; then
        TARGET_VERSION="$1"
      else
        die "Unexpected argument '$1'."
      fi
      shift
      ;;
    esac
  done

  local COMPOSE_WORKDIR="$SUPABASE_ROOT"
  local COMPOSE_FLAGS=()

  resolve_compose_context() {
    if [ "$IS_SUBMODULE" = true ]; then
      COMPOSE_WORKDIR="$PARENT_ROOT"
    else
      COMPOSE_WORKDIR="$SUPABASE_ROOT"
    fi

    local chosen_files="$COMPOSE_FILES_ARG"

    if [ -z "$chosen_files" ] && [ "$IS_SUBMODULE" = true ]; then
      local candidates=()
      local f
      for f in \
        docker-compose.yml \
        docker-compose.yaml \
        compose.yml \
        compose.yaml \
        docker-compose.prod.yml \
        docker-compose.dev.yml \
        docker-compose.staging.yml \
        docker-compose.local.yml \
        compose.prod.yml \
        compose.dev.yml; do
        [ -f "${PARENT_ROOT}/${f}" ] && candidates+=("$f")
      done

      local default_idx=1
      if { [ -L "${PARENT_ROOT}/docker-compose.yml" ] && [ -e "${PARENT_ROOT}/docker-compose.yml" ]; } ||
        { [ -L "${PARENT_ROOT}/compose.yml" ] && [ -e "${PARENT_ROOT}/compose.yml" ]; }; then
        default_idx=1
      elif [ -L "${SUPABASE_ROOT}/.env" ]; then
        local link_target
        link_target=$(readlink "${SUPABASE_ROOT}/.env")
        for i in "${!candidates[@]}"; do
          if [[ "$link_target" == *prod* ]] && [[ "${candidates[$i]}" == *prod* ]]; then
            default_idx=$((i + 1))
          elif [[ "$link_target" == *dev* ]] && [[ "${candidates[$i]}" == *dev* ]]; then
            default_idx=$((i + 1))
          elif [[ "$link_target" == *stag* ]] && [[ "${candidates[$i]}" == *stag* ]]; then
            default_idx=$((i + 1))
          elif [[ "$link_target" == *local* ]] && [[ "${candidates[$i]}" == *local* ]]; then
            default_idx=$((i + 1))
          fi
        done
      fi

      if [ "${#candidates[@]}" -eq 1 ]; then
        chosen_files="${candidates[0]}"
      elif [ "${#candidates[@]}" -gt 1 ]; then
        if [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
          chosen_files="${candidates[$((default_idx - 1))]}"
        else
          info "Select Parent Repository Compose Stack"
          for i in "${!candidates[@]}"; do
            local mark=""
            [ $((i + 1)) -eq "$default_idx" ] && mark=" ${C_GREEN}(default)${C_RESET}"
            printf '    [%d] %s%s\n' $((i + 1)) "${candidates[$i]}" "$mark"
          done
          printf '    Enter choice [%d] or custom colon-separated file(s): ' "$default_idx"
          local sel
          read -r sel
          [ -z "$sel" ] && sel="$default_idx"
          if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#candidates[@]}" ]; then
            chosen_files="${candidates[$((sel - 1))]}"
          else
            chosen_files="$sel"
          fi
        fi
      fi
    fi

    COMPOSE_FLAGS=()
    if [ -n "$chosen_files" ]; then
      local IFS=':'
      for cf in $chosen_files; do
        [ -f "${COMPOSE_WORKDIR}/${cf}" ] || die "Compose file '${COMPOSE_WORKDIR}/${cf}' not found."
        COMPOSE_FLAGS+=("-f" "$cf")
      done
    fi
  }

  run_compose() {
    (cd "$COMPOSE_WORKDIR" && docker compose "${COMPOSE_FLAGS[@]}" "$@")
  }

  ensure_external_networks() {
    docker info >/dev/null 2>&1 || return 0
    local ext_nets
    ext_nets=$(run_compose config 2>/dev/null | awk '
      function flush_net() {
        if (is_ext && net_key != "") {
          target = (net_name != "" ? net_name : net_key)
          if (target != "default" && target != "bridge" && target != "host" && target != "none") {
            print target
          }
        }
        net_key = ""; net_name = ""; is_ext = 0
      }
      /^networks:/ { in_net = 1; next }
      in_net && /^[^[:space:]]/ { flush_net(); in_net = 0 }
      in_net && /^  [a-zA-Z0-9_.-]+:/ {
        flush_net()
        net_key = $1
        sub(/:$/, "", net_key)
        next
      }
      in_net && /^    name:/ {
        net_name = $2
        gsub(/^["'\'']|["'\'']$/, "", net_name)
        next
      }
      in_net && /^    external:[[:space:]]*true/ {
        is_ext = 1
        next
      }
      END {
        if (in_net) flush_net()
      }
    ' || true)
    local net
    for net in $ext_nets; do
      if ! docker network inspect "$net" >/dev/null 2>&1; then
        if docker network create "$net" >/dev/null 2>&1; then
          ok "Created external Docker network: ${net}"
        else
          warn "Could not auto-create external Docker network '${net}'."
        fi
      fi
    done
  }

  perform_rollback() {
    [ -f "$STATE_FILE" ] || die "No upgrade state file found at ${STATE_FILE}. Nothing to roll back."

    # shellcheck disable=SC1090
    source "$STATE_FILE"

    info "Rolling Back Upgrade"
    subinfo "Target commit : ${PREV_COMMIT:-unknown}"
    subinfo "Target ref    : ${PREV_REF:-detached}"
    [ -n "${ENV_BACKUP_DIR:-}" ] && subinfo "Env snapshot  : ${ENV_BACKUP_DIR}"
    [ -n "${DB_BACKUP_FILE:-}" ] && subinfo "DB snapshot   : ${DB_BACKUP_FILE}"

    if [ "$DRY_RUN" = true ]; then
      subinfo "[DRY RUN] Would revert git checkout, restore .env files, and restart containers."
      return 0
    fi

    if [ -n "${PREV_REF:-}" ] && git -C "$SUPABASE_ROOT" show-ref --verify --quiet "refs/heads/${PREV_REF}"; then
      git -C "$SUPABASE_ROOT" checkout "$PREV_REF"
      git -C "$SUPABASE_ROOT" reset --hard "$PREV_COMMIT"
    else
      git -C "$SUPABASE_ROOT" checkout "$PREV_COMMIT"
    fi

    if [ -n "${ENV_BACKUP_DIR:-}" ] && [ -d "$ENV_BACKUP_DIR" ]; then
      local f
      for f in "${ENV_BACKUP_DIR}"/.env*; do
        [ -f "$f" ] || continue
        cp -a "$f" "${SUPABASE_ROOT}/$(basename "$f")"
      done
      ok "Restored .env files from ${ENV_BACKUP_DIR}"
      sync_client_env_files "$SUPABASE_ROOT"
    fi

    if [ "$IS_SUBMODULE" = true ] && [ -n "${PREV_SUBMODULE_BRANCH:-}" ]; then
      git -C "$PARENT_ROOT" config -f .gitmodules "submodule.${SUBMODULE_REL}.branch" "$PREV_SUBMODULE_BRANCH"
    fi

    if [ "$SKIP_RESTART" = false ]; then
      resolve_compose_context
      if run_compose config --quiet >/dev/null 2>&1; then
        ensure_external_networks
        subinfo "Restarting stack with previous version images..."
        run_compose up -d --remove-orphans
      else
        warn "Compose stack is not configured on this host; skipped container restart."
      fi
    fi

    if [ -n "${DB_BACKUP_FILE:-}" ] && [ -f "$DB_BACKUP_FILE" ]; then
      echo ""
      warn "Database data was NOT overwritten automatically."
      subinfo "If database schema migrations ran and need reverting, restore manually with:"
      subinfo "  gunzip -c \"${DB_BACKUP_FILE}\" | docker compose exec -T db psql -U supabase_admin -d postgres"
    fi

    ok "Rollback complete."
  }

  if [ "$DO_ROLLBACK" = true ]; then
    perform_rollback
    return 0
  fi

  # --- Pre-Flight & Version Discovery ---------------------------------------

  info "Inspecting Current Deployment"

  if [ "$IS_SUBMODULE" = true ]; then
    subinfo "Mode           : Git Submodule inside '${PARENT_ROOT}'"
    subinfo "Submodule Path : ${SUBMODULE_REL}"
  else
    subinfo "Mode           : Standalone Repository ('${SUPABASE_ROOT}')"
  fi

  ensure_git_excludes "$SUPABASE_ROOT"

  local PREV_COMMIT PREV_SHORT PREV_TAG PREV_BRANCH PREV_UPSTREAM PREV_SUBMODULE_BRANCH=""
  PREV_COMMIT=$(git -C "$SUPABASE_ROOT" rev-parse HEAD)
  PREV_SHORT=$(git -C "$SUPABASE_ROOT" rev-parse --short HEAD)
  PREV_TAG=$(git -C "$SUPABASE_ROOT" describe --tags --exact-match 2>/dev/null || true)
  PREV_BRANCH=$(git -C "$SUPABASE_ROOT" symbolic-ref --short HEAD 2>/dev/null || true)
  PREV_UPSTREAM=$(tr -d '[:space:]' <"${SUPABASE_ROOT}/.upstream-version" 2>/dev/null || echo "unknown")
  if [ "$IS_SUBMODULE" = true ]; then
    PREV_SUBMODULE_BRANCH=$(git -C "$PARENT_ROOT" config -f .gitmodules --get "submodule.${SUBMODULE_REL}.branch" 2>/dev/null || true)
  fi

  subinfo "Current Commit : ${PREV_SHORT} (${PREV_BRANCH:-${PREV_TAG:-detached HEAD}})"
  subinfo "Upstream Base  : ${PREV_UPSTREAM}"
  [ -n "$PREV_SUBMODULE_BRANCH" ] && subinfo "Tracked Branch : ${PREV_SUBMODULE_BRANCH}"

  if ! git -C "$SUPABASE_ROOT" diff --quiet || ! git -C "$SUPABASE_ROOT" diff --cached --quiet; then
    die "Uncommitted modifications exist inside '${SUPABASE_ROOT}'. Commit, stash, or revert them before upgrading."
  fi

  info "Fetching Available Versions from Origin"
  git -C "$SUPABASE_ROOT" fetch --tags --prune origin

  local AVAILABLE_TAGS=()
  local tag
  while IFS= read -r tag; do
    [ -n "$tag" ] && AVAILABLE_TAGS+=("$tag")
  done < <(git -C "$SUPABASE_ROOT" tag -l 'v*' | sort -V -r)

  if [ -z "$TARGET_VERSION" ]; then
    [ "$AUTO_YES" = false ] && [ -t 0 ] || die "Specify a target version when running non-interactively (e.g. ./nodewave/manage.sh upgrade v0.8.5)."

    info "Available Supabase Versions"
    local LIMIT=12 COUNT=0
    for tag in "${AVAILABLE_TAGS[@]}"; do
      COUNT=$((COUNT + 1))
      [ "$COUNT" -gt "$LIMIT" ] && break

      local HAS_REL=""
      if git -C "$SUPABASE_ROOT" show-ref --verify --quiet "refs/remotes/origin/release/${tag}"; then
        HAS_REL="release/${tag}"
      fi

      local MARKER=""
      if [ "$tag" = "$PREV_TAG" ] || [ "release/${tag}" = "$PREV_BRANCH" ] || [ "release/${tag}" = "$PREV_SUBMODULE_BRANCH" ]; then
        MARKER=" ${C_GREEN}<-- current${C_RESET}"
      fi

      printf '    [%2d] %-10s %s(%s)%s%s\n' "$COUNT" "$tag" "$C_DIM" "${HAS_REL:-tag only}" "$C_RESET" "$MARKER"
    done

    echo ""
    subinfo "Enter a number [1-${COUNT}], a version (e.g. v0.8.5), 'release/v0.8.5', or 'main':"
    printf '    Target version: '
    local USER_CHOICE
    read -r USER_CHOICE
    [ -n "$USER_CHOICE" ] || die "No version selected."

    if [[ "$USER_CHOICE" =~ ^[0-9]+$ ]] && [ "$USER_CHOICE" -ge 1 ] && [ "$USER_CHOICE" -le "$COUNT" ]; then
      TARGET_VERSION="${AVAILABLE_TAGS[$((USER_CHOICE - 1))]}"
    else
      TARGET_VERSION="$USER_CHOICE"
    fi
  fi

  if [[ "$TARGET_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    TARGET_VERSION="v${TARGET_VERSION}"
  fi

  local CHECKOUT_REF="" CHECKOUT_KIND="" TRACK_BRANCH_FOR_SUBMODULE=""

  if [[ "$TARGET_VERSION" == release/* ]]; then
    git -C "$SUPABASE_ROOT" show-ref --verify --quiet "refs/remotes/origin/${TARGET_VERSION}" ||
      die "Remote branch 'origin/${TARGET_VERSION}' does not exist."
    CHECKOUT_REF="$TARGET_VERSION"
    CHECKOUT_KIND="branch"
    TRACK_BRANCH_FOR_SUBMODULE="$TARGET_VERSION"
  elif [ "$TARGET_VERSION" = "main" ]; then
    CHECKOUT_REF="main"
    CHECKOUT_KIND="branch"
    TRACK_BRANCH_FOR_SUBMODULE="main"
  else
    local HAS_RELEASE_BRANCH=false HAS_TAG=false
    git -C "$SUPABASE_ROOT" show-ref --verify --quiet "refs/remotes/origin/release/${TARGET_VERSION}" && HAS_RELEASE_BRANCH=true
    git -C "$SUPABASE_ROOT" show-ref --verify --quiet "refs/tags/${TARGET_VERSION}" && HAS_TAG=true

    [ "$HAS_RELEASE_BRANCH" = true ] || [ "$HAS_TAG" = true ] ||
      die "Version '${TARGET_VERSION}' not found as a tag or release branch on origin."

    if [ -z "$CHANNEL_PREF" ]; then
      if [ "$HAS_RELEASE_BRANCH" = true ] && [ "$HAS_TAG" = true ]; then
        if [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
          [ "$IS_SUBMODULE" = true ] && CHANNEL_PREF="release" || CHANNEL_PREF="tag"
        else
          echo ""
          subinfo "How would you like to track ${C_BOLD}${TARGET_VERSION}${C_RESET}?"
          printf '    [1] %srelease/%s%s (Recommended: tracks Nodewave overlay updates on %s)\n' "$C_BOLD" "$TARGET_VERSION" "$C_RESET" "$TARGET_VERSION"
          printf '    [2] %s%s%s         (Immutable point-in-time tag)\n' "$C_BOLD" "$TARGET_VERSION" "$C_RESET"
          local local_def="1"
          [ "$IS_SUBMODULE" = false ] && local_def="2"
          printf '    Choice [%s]: ' "$local_def"
          local ch_sel
          read -r ch_sel
          [ -z "$ch_sel" ] && ch_sel="$local_def"
          [ "$ch_sel" = "1" ] && CHANNEL_PREF="release" || CHANNEL_PREF="tag"
        fi
      elif [ "$HAS_RELEASE_BRANCH" = true ]; then
        CHANNEL_PREF="release"
      else
        CHANNEL_PREF="tag"
      fi
    fi

    if [ "$CHANNEL_PREF" = "release" ]; then
      [ "$HAS_RELEASE_BRANCH" = true ] || die "Release branch 'release/${TARGET_VERSION}' does not exist."
      CHECKOUT_REF="release/${TARGET_VERSION}"
      CHECKOUT_KIND="branch"
      TRACK_BRANCH_FOR_SUBMODULE="release/${TARGET_VERSION}"
    else
      [ "$HAS_TAG" = true ] || die "Tag '${TARGET_VERSION}' does not exist."
      CHECKOUT_REF="$TARGET_VERSION"
      CHECKOUT_KIND="tag"
      TRACK_BRANCH_FOR_SUBMODULE=""
    fi
  fi

  local TARGET_COMMIT TARGET_SHORT
  if [ "$CHECKOUT_KIND" = "branch" ]; then
    TARGET_COMMIT=$(git -C "$SUPABASE_ROOT" rev-parse "origin/${CHECKOUT_REF}")
  else
    TARGET_COMMIT=$(git -C "$SUPABASE_ROOT" rev-parse "${CHECKOUT_REF}^{commit}")
  fi
  TARGET_SHORT=$(git -C "$SUPABASE_ROOT" rev-parse --short "$TARGET_COMMIT")

  subinfo "Selected Target: ${C_BOLD}${CHECKOUT_REF}${C_RESET} (${TARGET_SHORT})"

  local SUBMODULE_PENDING=false
  if [ "$IS_SUBMODULE" = true ]; then
    if [ "$PREV_SUBMODULE_BRANCH" != "$TRACK_BRANCH_FOR_SUBMODULE" ] || ! git -C "$PARENT_ROOT" diff --quiet -- "$SUBMODULE_REL"; then
      SUBMODULE_PENDING=true
    fi
  fi

  if [ "$PREV_COMMIT" = "$TARGET_COMMIT" ] && [ "$SUBMODULE_PENDING" = false ]; then
    ok "Already at ${CHECKOUT_REF} (${TARGET_SHORT})."
    if ! confirm_action "Re-run image pull, .env check, and image cleanup anyway?" "n"; then
      return 0
    fi
  fi

  # --- Snapshot Current Docker Images ---------------------------------------

  if [ "$SKIP_RESTART" = false ]; then
    resolve_compose_context
  fi

  info "Snapshotting Active Docker Images Before Upgrade"

  local OLD_IMAGE_PAIRS=() OLD_IMAGE_REFS=()
  if [ "$SKIP_RESTART" = false ] && docker info >/dev/null 2>&1; then
    local cid pair img_ref img_id
    while IFS= read -r cid; do
      [ -n "$cid" ] || continue
      pair=$(docker inspect --format '{{.Config.Image}}|{{.Image}}' "$cid" 2>/dev/null || true)
      if [ -n "$pair" ]; then
        OLD_IMAGE_PAIRS+=("$pair")
        OLD_IMAGE_REFS+=("${pair%%|*}")
      fi
    done < <(run_compose ps -a -q 2>/dev/null || true)

    while IFS= read -r img_ref; do
      [ -n "$img_ref" ] || continue
      OLD_IMAGE_REFS+=("$img_ref")
      img_id=$(docker image inspect --format '{{.Id}}' "$img_ref" 2>/dev/null || true)
      [ -n "$img_id" ] && OLD_IMAGE_PAIRS+=("${img_ref}|${img_id}")
    done < <(run_compose config --images 2>/dev/null || true)
  fi

  local UNIQUE_OLD_PAIRS=() UNIQUE_OLD_REFS=() line
  if [ "${#OLD_IMAGE_PAIRS[@]}" -gt 0 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && UNIQUE_OLD_PAIRS+=("$line")
    done < <(printf '%s\n' "${OLD_IMAGE_PAIRS[@]}" | sort -u)
  fi
  if [ "${#OLD_IMAGE_REFS[@]}" -gt 0 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && UNIQUE_OLD_REFS+=("$line")
    done < <(printf '%s\n' "${OLD_IMAGE_REFS[@]}" | sort -u)
  fi

  subinfo "Captured ${#UNIQUE_OLD_REFS[@]} image reference(s) from current version."

  if [ "$DRY_RUN" = true ]; then
    info "Dry Run Summary (No Changes Made)"
    subinfo "Current ref   : ${PREV_BRANCH:-${PREV_TAG:-$PREV_SHORT}} (${PREV_SHORT})"
    subinfo "Target ref    : ${CHECKOUT_REF} (${TARGET_SHORT})"
    subinfo "Compose dir   : ${COMPOSE_WORKDIR}"
    subinfo "Compose flags : ${COMPOSE_FLAGS[*]:-(default)}"
    if [ "$IS_SUBMODULE" = true ]; then
      subinfo "Parent repo   : ${PARENT_ROOT}"
      subinfo "Submodule     : ${SUBMODULE_REL} (branch -> ${TRACK_BRANCH_FOR_SUBMODULE:-<detached tag>})"
    fi
    echo ""
    subinfo "Changelog preview (${PREV_SHORT}..${TARGET_SHORT}):"
    git -C "$SUPABASE_ROOT" diff "${PREV_COMMIT}..${TARGET_COMMIT}" -- CHANGELOG.md | head -n 40 || true
    return 0
  fi

  # --- Pre-Upgrade Backup ---------------------------------------------------

  local STAMP ENV_BACKUP_DIR DB_BACKUP_FILE=""
  STAMP=$(date -u +"%Y%m%dT%H%M%SZ")
  ENV_BACKUP_DIR="${SUPABASE_ROOT}/backups/env-pre-upgrade-${STAMP}"

  if [ "$SKIP_BACKUP" = false ]; then
    info "Pre-Upgrade Backup"
    if confirm_action "Create database & .env backup before upgrading?" "y"; then
      mkdir -p "$ENV_BACKUP_DIR"
      local env_f
      while IFS= read -r env_f; do
        [ -n "$env_f" ] && cp -a "$env_f" "${ENV_BACKUP_DIR}/$(basename "$env_f")"
      done < <(_upg_discover_env_files "$SUPABASE_ROOT")
      ok "Environment files backed up to ${ENV_BACKUP_DIR}"

      if docker ps --filter "status=running" --format '{{.Names}}\t{{.Image}}' | grep -Eq 'supabase-db|-db(-1)?$|supabase/postgres'; then
        DB_BACKUP_FILE=$(cmd_backup --quiet 2>/dev/null || true)
        if [ -n "$DB_BACKUP_FILE" ]; then
          ok "Database backup saved to ${DB_BACKUP_FILE}"
        else
          warn "Database backup returned no file path; verify backups/ directory."
        fi
      else
        warn "No running Postgres container detected; skipped database dump."
      fi
    else
      warn "Skipped pre-upgrade backup."
    fi
  fi

  cat >"$STATE_FILE" <<EOF
PREV_COMMIT="${PREV_COMMIT}"
PREV_REF="${PREV_BRANCH}"
PREV_SUBMODULE_BRANCH="${PREV_SUBMODULE_BRANCH}"
ENV_BACKUP_DIR="${ENV_BACKUP_DIR}"
DB_BACKUP_FILE="${DB_BACKUP_FILE}"
EOF

  # --- Checkout Target Version ----------------------------------------------

  info "Checking Out ${CHECKOUT_REF}"

  if [ "$CHECKOUT_KIND" = "branch" ]; then
    git -C "$SUPABASE_ROOT" checkout -B "$CHECKOUT_REF" "origin/${CHECKOUT_REF}"
  else
    git -C "$SUPABASE_ROOT" checkout "$CHECKOUT_REF"
  fi

  if [ -f "${SUPABASE_ROOT}/.upstream-version" ]; then
    local NEW_UPSTREAM
    NEW_UPSTREAM=$(tr -d '[:space:]' <"${SUPABASE_ROOT}/.upstream-version")
    printf 'ref=%s\n' "$NEW_UPSTREAM" >"${SUPABASE_ROOT}/.supabase-version"
    ok "Checked out ${CHECKOUT_REF} (upstream ${NEW_UPSTREAM})"
  else
    ok "Checked out ${CHECKOUT_REF}"
  fi

  # --- Changelog & Postgres Major Version Check -----------------------------

  info "Reviewing Release Notes & Compatibility"

  local CHANGELOG_DIFF
  CHANGELOG_DIFF=$(git -C "$SUPABASE_ROOT" diff "${PREV_COMMIT}..HEAD" -- CHANGELOG.md | grep '^+[^+]' | sed 's/^+//' | head -n 35 || true)
  if [ -n "$CHANGELOG_DIFF" ]; then
    subinfo "Highlights from CHANGELOG.md:"
    printf '%s\n' "$CHANGELOG_DIFF" | sed 's/^/      /'
  else
    subinfo "No CHANGELOG.md changes between ${PREV_SHORT} and ${TARGET_SHORT}."
  fi

  if [ "$SKIP_RESTART" = false ] && [ -f "${SUPABASE_ROOT}/volumes/db/data/PG_VERSION" ]; then
    local DATA_PG_VER NEW_DB_IMG
    DATA_PG_VER=$(tr -d '[:space:]' <"${SUPABASE_ROOT}/volumes/db/data/PG_VERSION")
    NEW_DB_IMG=$(run_compose config 2>/dev/null | awk '/image:.*supabase\/postgres:/{print $2; exit}' || true)
    if [ "$DATA_PG_VER" = "15" ] && [[ "$NEW_DB_IMG" == *":17."* ]]; then
      echo ""
      warn "Existing database volume is PostgreSQL 15, while the target compose stack uses ${NEW_DB_IMG} (PG 17)!"
      warn "Starting PG 17 directly on PG 15 data will fail unless you either:"
      warn "  1. Enable 'docker-compose.pg15.yml' in COMPOSE_FILE, OR"
      warn "  2. Run './nodewave/manage.sh upgrade-pg17' after upgrading."
      confirm_action "Continue anyway?" "n" || die "Aborted so you can configure PG 15 / PG 17 migration first."
    fi
  fi

  # --- .env Key Diff & Unified .env.clients Refresh -------------------------

  if [ "$SKIP_ENV_SYNC" = false ] && [ -f "${SUPABASE_ROOT}/.env.example" ]; then
    info "Auditing Environment Variables Against Templates"

    local TEMPLATE_FILES=("${SUPABASE_ROOT}/.env.example")
    [ -f "${SUPABASE_ROOT}/.env.nodewave.example" ] && TEMPLATE_FILES+=("${SUPABASE_ROOT}/.env.nodewave.example")

    local env_file
    while IFS= read -r env_file; do
      [ -n "$env_file" ] || continue

      local MISSING_KEYS
      MISSING_KEYS=$(awk -F= '
        /^[A-Z0-9_]+=/ {
          if (ARGIND == 1) { seen[$1] = 1 }
          else if (!($1 in seen)) { print $1; seen[$1] = 1 }
        }
      ' "$env_file" "${TEMPLATE_FILES[@]}")

      if [ -z "$MISSING_KEYS" ]; then
        ok "$(basename "$env_file"): all template keys are present."
        continue
      fi

      local MISSING_COUNT
      MISSING_COUNT=$(printf '%s\n' "$MISSING_KEYS" | wc -l | tr -d ' ')
      warn "$(basename "$env_file") is missing ${MISSING_COUNT} key(s) from template(s):"
      printf '%s\n' "$MISSING_KEYS" | sed 's/^/      - /'

      if confirm_action "Append missing default variables to $(basename "$env_file")?" "y"; then
        {
          echo ""
          echo "# Added by nodewave/manage.sh upgrade on ${STAMP} (${CHECKOUT_REF})"
          local mkey
          while IFS= read -r mkey; do
            [ -n "$mkey" ] || continue
            grep -h -m1 "^${mkey}=" "${TEMPLATE_FILES[@]}" 2>/dev/null | head -n1 || true
          done <<<"$MISSING_KEYS"
        } >>"$env_file"
        ok "Appended missing keys to $(basename "$env_file")."
      fi

      if grep -q '^SUPABASE_PUBLISHABLE_KEY=$' "$env_file" && [ -f "${SUPABASE_ROOT}/utils/add-new-auth-keys.sh" ]; then
        if confirm_action "Generate asymmetric ES256 & opaque API keys for $(basename "$env_file") now?" "y"; then
          (
            cd "$SUPABASE_ROOT"
            local local_link="" local_real=""
            if [ -L .env ]; then
              local_link=$(readlink .env)
              local_real=$(resolve_env_file .env)
            fi
            if [ "$(basename "$env_file")" != ".env" ] && [ "$env_file" != "$local_real" ]; then
              [ -L .env ] && rm -f .env
              cp -a "$env_file" .env
              sh ./utils/add-new-auth-keys.sh --update-env >/dev/null
              mv .env "$env_file"
              [ -n "$local_link" ] && ln -sfn "$local_link" .env
            else
              [ -L .env ] && rm -f .env && cp -a "$env_file" .env
              sh ./utils/add-new-auth-keys.sh --update-env >/dev/null
              if [ -n "$local_link" ]; then
                mv .env "$env_file"
                ln -sfn "$local_link" .env
              fi
            fi
            git checkout -- docker-compose.yml 2>/dev/null || true
            rm -f .env.old docker-compose.yml.old
          )
          ok "Generated asymmetric auth keys."
        fi
      fi
    done < <(_upg_discover_env_files "$SUPABASE_ROOT")

    if [ -f "${SUPABASE_ROOT}/.env" ]; then
      sync_client_env_files "$SUPABASE_ROOT"
      ok "Refreshed unified .env.clients"
    fi
  fi

  # --- Validate Compose, Compare Images & Pull ------------------------------

  if [ "$SKIP_RESTART" = false ]; then
    info "Validating Compose Configuration"

    while true; do
      local COMPOSE_ERR
      if COMPOSE_ERR=$(run_compose config --quiet 2>&1); then
        ok "Compose configuration validated."
        break
      fi

      echo ""
      warn "Docker Compose configuration validation failed:"
      printf '%s\n' "$COMPOSE_ERR" | sed 's/^/      /'
      echo ""

      if [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
        die "Docker Compose validation failed in non-interactive mode (pass --skip-restart to update git submodule only)."
      fi

      subinfo "Choose how to proceed:"
      printf '    [r] Retry validation (after fixing/initializing missing .env files)\n'
      printf '    [s] Skip container pull/restart and continue with git submodule update\n'
      printf '    [b] Roll back checkout to %s and exit\n' "${PREV_BRANCH:-${PREV_TAG:-$PREV_SHORT}}"
      printf '    [a] Abort without rolling back\n'
      printf '    Choice [r/s/b/a]: '
      local val_choice
      read -r val_choice
      case "$val_choice" in
      [Rr]) continue ;;
      [Ss])
        SKIP_RESTART=true
        warn "Skipped container pull/restart."
        break
        ;;
      [Bb])
        perform_rollback
        return 1
        ;;
      *)
        die "Aborted due to Docker Compose validation error."
        ;;
      esac
    done
  fi

  if [ "$SKIP_RESTART" = false ]; then
    ensure_external_networks

    info "Comparing Images & Checking Pull Sizes (${PREV_BRANCH:-${PREV_TAG:-$PREV_SHORT}} -> ${CHECKOUT_REF})"

    local NEW_IMAGE_REFS=() img_ref
    while IFS= read -r img_ref; do
      [ -n "$img_ref" ] && NEW_IMAGE_REFS+=("$img_ref")
    done < <(run_compose config --images 2>/dev/null | sort -u || true)

    local SHARED_REFS=() UPDATED_REFS=() TO_PULL_REFS=() ALREADY_LOCAL_COUNT=0
    local new_ref old_ref is_shared
    for new_ref in "${NEW_IMAGE_REFS[@]}"; do
      is_shared=false
      for old_ref in "${UNIQUE_OLD_REFS[@]}"; do
        if [ "$new_ref" = "$old_ref" ]; then
          is_shared=true
          break
        fi
      done

      if [ "$is_shared" = true ]; then
        SHARED_REFS+=("$new_ref")
      else
        UPDATED_REFS+=("$new_ref")
      fi

      if docker image inspect "$new_ref" >/dev/null 2>&1; then
        ALREADY_LOCAL_COUNT=$((ALREADY_LOCAL_COUNT + 1))
      else
        TO_PULL_REFS+=("$new_ref")
      fi
    done

    local REMOTE_SIZE_LINES=() sz_line
    if [ "${#TO_PULL_REFS[@]}" -gt 0 ]; then
      subinfo "Querying registry manifest sizes for ${#TO_PULL_REFS[@]} uncached image(s)..."
      while IFS= read -r sz_line; do
        [ -n "$sz_line" ] && REMOTE_SIZE_LINES+=("$sz_line")
      done < <(_upg_query_remote_image_sizes "${TO_PULL_REFS[@]}")
    fi

    _lookup_remote_size() {
      local target="$1" entry
      for entry in "${REMOTE_SIZE_LINES[@]}"; do
        if [ "${entry%%|*}" = "$target" ]; then
          printf '%s\n' "${entry##*|}"
          return 0
        fi
      done
      printf -- '-1\n'
    }

    local TOTAL_PULL_BYTES=0 SIZED_PULL_COUNT=0 UNSIZED_PULL_COUNT=0
    local local_sz r_sz sz_h

    if [ "${#SHARED_REFS[@]}" -gt 0 ]; then
      echo ""
      subinfo "${C_BOLD}Unchanged / shared images (${#SHARED_REFS[@]}) — same in current & ${CHECKOUT_REF}:${C_RESET}"
      local s_ref
      for s_ref in "${SHARED_REFS[@]}"; do
        local_sz=$(docker image inspect --format '{{.Size}}' "$s_ref" 2>/dev/null || true)
        if [ -n "$local_sz" ]; then
          sz_h=$(_upg_format_bytes "$local_sz")
          printf '      %s[=]%s %-54s %s(cached locally: %s)%s\n' \
            "$C_DIM" "$C_RESET" "$s_ref" "$C_DIM" "$sz_h" "$C_RESET"
        else
          r_sz=$(_lookup_remote_size "$s_ref")
          if [ "$r_sz" -gt 0 ] 2>/dev/null; then
            TOTAL_PULL_BYTES=$((TOTAL_PULL_BYTES + r_sz))
            SIZED_PULL_COUNT=$((SIZED_PULL_COUNT + 1))
            sz_h=$(_upg_format_bytes "$r_sz")
            printf '      %s[=]%s %-54s %s(not local, to pull: ~%s)%s\n' \
              "$C_YELLOW" "$C_RESET" "$s_ref" "$C_YELLOW" "$sz_h" "$C_RESET"
          else
            UNSIZED_PULL_COUNT=$((UNSIZED_PULL_COUNT + 1))
            printf '      %s[=]%s %-54s %s(not local, to pull: size unknown)%s\n' \
              "$C_YELLOW" "$C_RESET" "$s_ref" "$C_YELLOW" "$C_RESET"
          fi
        fi
      done
    fi

    if [ "${#UPDATED_REFS[@]}" -gt 0 ]; then
      echo ""
      subinfo "${C_BOLD}Upgraded / new images in ${CHECKOUT_REF} (${#UPDATED_REFS[@]}):${C_RESET}"
      local u_ref u_repo u_tag prev_tag_match label badge
      for u_ref in "${UPDATED_REFS[@]}"; do
        u_repo=$(_upg_image_repo "$u_ref")
        u_tag=$(_upg_image_tag "$u_ref")
        prev_tag_match=""
        for old_ref in "${UNIQUE_OLD_REFS[@]}"; do
          if [ "$(_upg_image_repo "$old_ref")" = "$u_repo" ]; then
            prev_tag_match=$(_upg_image_tag "$old_ref")
            break
          fi
        done

        if [ -n "$prev_tag_match" ]; then
          label="${u_repo}: ${prev_tag_match} -> ${u_tag}"
          badge="${C_CYAN}[^]${C_RESET}"
        else
          label="${u_ref} (new)"
          badge="${C_GREEN}[+]${C_RESET}"
        fi

        local_sz=$(docker image inspect --format '{{.Size}}' "$u_ref" 2>/dev/null || true)
        if [ -n "$local_sz" ]; then
          sz_h=$(_upg_format_bytes "$local_sz")
          printf '      %s %-54s %s(already local: %s)%s\n' \
            "$badge" "$label" "$C_GREEN" "$sz_h" "$C_RESET"
        else
          r_sz=$(_lookup_remote_size "$u_ref")
          if [ "$r_sz" -gt 0 ] 2>/dev/null; then
            TOTAL_PULL_BYTES=$((TOTAL_PULL_BYTES + r_sz))
            SIZED_PULL_COUNT=$((SIZED_PULL_COUNT + 1))
            sz_h=$(_upg_format_bytes "$r_sz")
            printf '      %s %-54s %s(to pull: ~%s)%s\n' \
              "$badge" "$label" "$C_YELLOW" "$sz_h" "$C_RESET"
          else
            UNSIZED_PULL_COUNT=$((UNSIZED_PULL_COUNT + 1))
            printf '      %s %-54s %s(to pull: size unknown)%s\n' \
              "$badge" "$label" "$C_YELLOW" "$C_RESET"
          fi
        fi
      done
    fi

    local REMOVED_OLD_REFS=() still_present
    for old_ref in "${UNIQUE_OLD_REFS[@]}"; do
      still_present=false
      for new_ref in "${NEW_IMAGE_REFS[@]}"; do
        if [ "$old_ref" = "$new_ref" ]; then
          still_present=true
          break
        fi
      done
      [ "$still_present" = false ] && REMOVED_OLD_REFS+=("$old_ref")
    done

    if [ "${#REMOVED_OLD_REFS[@]}" -gt 0 ]; then
      echo ""
      subinfo "${C_BOLD}Superseded / removed images from current version (${#REMOVED_OLD_REFS[@]}):${C_RESET}"
      local r_ref
      for r_ref in "${REMOVED_OLD_REFS[@]}"; do
        local_sz=$(docker image inspect --format '{{.Size}}' "$r_ref" 2>/dev/null || true)
        if [ -n "$local_sz" ]; then
          sz_h=$(_upg_format_bytes "$local_sz")
          printf '      %s[-]%s %-54s %s(on disk: %s)%s\n' \
            "$C_RED" "$C_RESET" "$r_ref" "$C_DIM" "$sz_h" "$C_RESET"
        else
          printf '      %s[-]%s %-54s\n' "$C_RED" "$C_RESET" "$r_ref"
        fi
      done
    fi

    echo ""
    local TOTAL_PULL_HUMAN
    TOTAL_PULL_HUMAN=$(_upg_format_bytes "$TOTAL_PULL_BYTES")
    subinfo "${C_BOLD}Image Summary:${C_RESET}"
    subinfo "  Shared / unchanged images      : ${#SHARED_REFS[@]}"
    subinfo "  Target images already local    : ${ALREADY_LOCAL_COUNT} of ${#NEW_IMAGE_REFS[@]}"
    if [ "${#TO_PULL_REFS[@]}" -eq 0 ]; then
      subinfo "  Images to pull from registry   : 0 (all target images are already cached locally)"
    elif [ "$UNSIZED_PULL_COUNT" -gt 0 ] && [ "$SIZED_PULL_COUNT" -gt 0 ]; then
      subinfo "  Images to pull from registry   : ${#TO_PULL_REFS[@]} (~${TOTAL_PULL_HUMAN} compressed across ${SIZED_PULL_COUNT} sized + ${UNSIZED_PULL_COUNT} unknown)"
    elif [ "$SIZED_PULL_COUNT" -gt 0 ]; then
      subinfo "  Images to pull from registry   : ${#TO_PULL_REFS[@]} (~${TOTAL_PULL_HUMAN} compressed total download)"
    else
      subinfo "  Images to pull from registry   : ${#TO_PULL_REFS[@]} (registry manifest sizes unavailable)"
    fi
    echo ""

    local DO_PULL=false
    if [ "${#TO_PULL_REFS[@]}" -eq 0 ]; then
      ok "No image downloads needed."
    elif [ "$PULL_PREF" = "yes" ]; then
      DO_PULL=true
    elif [ "$PULL_PREF" = "no" ]; then
      subinfo "Skipped image pull (--skip-pull)."
    else
      local PULL_PROMPT="Pull ${#TO_PULL_REFS[@]} image(s)"
      [ "$SIZED_PULL_COUNT" -gt 0 ] && PULL_PROMPT="${PULL_PROMPT} (~${TOTAL_PULL_HUMAN})"
      PULL_PROMPT="${PULL_PROMPT} for ${CHECKOUT_REF} now?"
      if confirm_action "$PULL_PROMPT" "y"; then
        DO_PULL=true
      else
        warn "Skipped pulling images."
      fi
    fi

    if [ "$DO_PULL" = true ]; then
      subinfo "Pulling container images for ${CHECKOUT_REF}..."
      run_compose pull
    elif [ "${#TO_PULL_REFS[@]}" -gt 0 ]; then
      if ! confirm_action "Some target images are not local. Recreate containers anyway (missing images will pull)?" "n"; then
        SKIP_RESTART=true
        warn "Skipped container recreation so uncached images are not pulled."
      fi
    fi
  fi

  if [ "$SKIP_RESTART" = false ]; then
    subinfo "Recreating updated containers..."
    run_compose up -d --remove-orphans

    sleep 3
    local UNHEALTHY
    UNHEALTHY=$(run_compose ps --format '{{.Name}}\t{{.Status}}' 2>/dev/null | grep -E 'Exit|Restarting|unhealthy' || true)
    if [ -n "$UNHEALTHY" ]; then
      warn "Some containers reported issues after restart:"
      printf '%s\n' "$UNHEALTHY" | sed 's/^/      /'
      if confirm_action "Roll back to ${PREV_BRANCH:-${PREV_TAG:-$PREV_SHORT}} now?" "y"; then
        perform_rollback
        return 1
      fi
    else
      ok "All stack services started cleanly."
    fi
  fi

  # --- Previous-Version Docker Image Cleanup --------------------------------

  if [ "$SKIP_RESTART" = false ] && [ "$IMAGE_CLEANUP_MODE" != "skip" ] && [ "${#UNIQUE_OLD_PAIRS[@]}" -gt 0 ]; then
    local IN_USE_IDS=() cid iid img_ref
    while IFS= read -r cid; do
      [ -n "$cid" ] || continue
      iid=$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)
      [ -n "$iid" ] && IN_USE_IDS+=("$iid")
    done < <(docker ps -a -q 2>/dev/null || true)

    while IFS= read -r img_ref; do
      [ -n "$img_ref" ] || continue
      iid=$(docker image inspect --format '{{.Id}}' "$img_ref" 2>/dev/null || true)
      [ -n "$iid" ] && IN_USE_IDS+=("$iid")
    done < <(run_compose config --images 2>/dev/null || true)

    local OBSOLETE_REFS=() OBSOLETE_IDS=() OBSOLETE_SIZES=() TOTAL_BYTES=0
    local pair ref id used u_id sz
    for pair in "${UNIQUE_OLD_PAIRS[@]}"; do
      ref="${pair%%|*}"
      id="${pair##*|}"

      used=false
      for u_id in "${IN_USE_IDS[@]}"; do
        if [ "$id" = "$u_id" ]; then
          used=true
          break
        fi
      done
      [ "$used" = true ] && continue

      sz=$(docker image inspect --format '{{.Size}}' "$id" 2>/dev/null || true)
      [ -n "$sz" ] || continue

      OBSOLETE_REFS+=("$ref")
      OBSOLETE_IDS+=("$id")
      OBSOLETE_SIZES+=("$sz")
      TOTAL_BYTES=$((TOTAL_BYTES + sz))
    done

    if [ "${#OBSOLETE_REFS[@]}" -eq 0 ]; then
      ok "No unused previous-version Docker images remain on disk."
    else
      info "Previous-Version Docker Images Available for Cleanup"
      local TOTAL_HUMAN
      TOTAL_HUMAN=$(_upg_format_bytes "$TOTAL_BYTES")
      subinfo "Found ${#OBSOLETE_REFS[@]} superseded image(s) not used by any container (${C_BOLD}${TOTAL_HUMAN}${C_RESET} total):"
      echo ""

      for i in "${!OBSOLETE_REFS[@]}"; do
        local short_id="${OBSOLETE_IDS[$i]#sha256:}"
        short_id="${short_id:0:12}"
        local sz_h
        sz_h=$(_upg_format_bytes "${OBSOLETE_SIZES[$i]}")
        printf '    [%2d] %-52s %s%-12s  %9s%s\n' \
          $((i + 1)) "${OBSOLETE_REFS[$i]}" "$C_DIM" "$short_id" "$sz_h" "$C_RESET"
      done
      echo ""

      local ACTION="$IMAGE_CLEANUP_MODE"
      if [ -z "$ACTION" ]; then
        if [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
          ACTION="skip"
        else
          subinfo "Choose cleanup action:"
          printf '    [a] Remove ALL %d superseded image(s) (%s)\n' "${#OBSOLETE_REFS[@]}" "$TOTAL_HUMAN"
          printf '    [s] Select specific images to remove (customizable)\n'
          printf '    [d] Remove ALL superseded image(s) + dangling (<none>) images\n'
          printf '    [k] Keep all previous images (skip cleanup for fast rollback)\n'
          printf '    Choice [a/s/d/K]: '
          local ch
          read -r ch
          case "$ch" in
          [Aa]) ACTION="all" ;;
          [Ss]) ACTION="select" ;;
          [Dd]) ACTION="dangling" ;;
          *) ACTION="skip" ;;
          esac
        fi
      fi

      local TO_REMOVE_REFS=() TO_REMOVE_IDS=()
      case "$ACTION" in
      all | dangling)
        TO_REMOVE_REFS=("${OBSOLETE_REFS[@]}")
        TO_REMOVE_IDS=("${OBSOLETE_IDS[@]}")
        ;;
      select)
        subinfo "Enter image numbers to remove (comma-separated or ranges, e.g. '1,3,5-7'), or 'all' / 'none':"
        printf '    Selection: '
        local sel_str
        read -r sel_str
        case "$sel_str" in
        "" | none | NONE)
          subinfo "No images selected; skipping removal."
          ;;
        all | ALL)
          TO_REMOVE_REFS=("${OBSOLETE_REFS[@]}")
          TO_REMOVE_IDS=("${OBSOLETE_IDS[@]}")
          ;;
        *)
          local IFS=','
          for token in $sel_str; do
            token=$(printf '%s' "$token" | tr -d ' ')
            if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
              local start="${BASH_REMATCH[1]}" end="${BASH_REMATCH[2]}" n
              for ((n = start; n <= end; n++)); do
                if [ "$n" -ge 1 ] && [ "$n" -le "${#OBSOLETE_REFS[@]}" ]; then
                  TO_REMOVE_REFS+=("${OBSOLETE_REFS[$((n - 1))]}")
                  TO_REMOVE_IDS+=("${OBSOLETE_IDS[$((n - 1))]}")
                fi
              done
            elif [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -le "${#OBSOLETE_REFS[@]}" ]; then
              TO_REMOVE_REFS+=("${OBSOLETE_REFS[$((token - 1))]}")
              TO_REMOVE_IDS+=("${OBSOLETE_IDS[$((token - 1))]}")
            else
              warn "Ignoring invalid selection '${token}'"
            fi
          done
          ;;
        esac
        ;;
      skip | *)
        subinfo "Kept all previous-version images."
        ;;
      esac

      if [ "${#TO_REMOVE_REFS[@]}" -gt 0 ]; then
        local REMOVED_COUNT=0
        for i in "${!TO_REMOVE_REFS[@]}"; do
          subinfo "Removing ${TO_REMOVE_REFS[$i]}..."
          if docker rmi "${TO_REMOVE_REFS[$i]}" >/dev/null 2>&1 || docker rmi "${TO_REMOVE_IDS[$i]}" >/dev/null 2>&1; then
            REMOVED_COUNT=$((REMOVED_COUNT + 1))
          else
            warn "Could not remove ${TO_REMOVE_REFS[$i]} (may still be tagged or referenced)."
          fi
        done

        if [ "$ACTION" = "dangling" ]; then
          subinfo "Pruning dangling (<none>) images..."
          docker image prune -f >/dev/null 2>&1 || true
        fi

        ok "Removed ${REMOVED_COUNT} previous-version image(s)."
      fi
    fi
  fi

  # --- Parent Repository Submodule Update & Git Commit ----------------------

  if [ "$IS_SUBMODULE" = true ]; then
    info "Updating Parent Repository Submodule Reference"

    if [ -n "$TRACK_BRANCH_FOR_SUBMODULE" ]; then
      git -C "$PARENT_ROOT" config -f .gitmodules "submodule.${SUBMODULE_REL}.branch" "$TRACK_BRANCH_FOR_SUBMODULE"
    else
      git -C "$PARENT_ROOT" config -f .gitmodules --unset "submodule.${SUBMODULE_REL}.branch" 2>/dev/null || true
    fi

    git -C "$PARENT_ROOT" add .gitmodules "$SUBMODULE_REL"

    if git -C "$PARENT_ROOT" diff --cached --quiet; then
      ok "Parent repository submodule pointer is already up to date."
    else
      local PARENT_BRANCH
      PARENT_BRANCH=$(git -C "$PARENT_ROOT" symbolic-ref --short HEAD 2>/dev/null || echo "HEAD")
      subinfo "Staged changes in '${PARENT_ROOT}' (branch: ${PARENT_BRANCH}):"
      git -C "$PARENT_ROOT" status -s -- .gitmodules "$SUBMODULE_REL" | sed 's/^/      /'
      echo ""

      local DO_COMMIT=false
      if [ "$AUTO_COMMIT" = "yes" ]; then
        DO_COMMIT=true
      elif [ "$AUTO_COMMIT" = "no" ]; then
        DO_COMMIT=false
      elif confirm_action "Commit submodule upgrade in parent repository (${PARENT_BRANCH})?" "y"; then
        DO_COMMIT=true
      fi

      if [ "$DO_COMMIT" = true ]; then
        local DEFAULT_MSG="chore(docker): upgrade supabase-docker to ${CHECKOUT_REF}"
        local FINAL_MSG="${COMMIT_MSG:-$DEFAULT_MSG}"
        if [ -z "$COMMIT_MSG" ] && [ "$AUTO_YES" = false ] && [ -t 0 ]; then
          printf '    Commit message [%s]: ' "$DEFAULT_MSG"
          local custom_msg
          read -r custom_msg
          [ -n "$custom_msg" ] && FINAL_MSG="$custom_msg"
        fi

        git -C "$PARENT_ROOT" commit -m "$FINAL_MSG" -- .gitmodules "$SUBMODULE_REL"
        ok "Committed submodule upgrade to '${PARENT_BRANCH}'."

        local DO_PUSH=false
        if [ "$AUTO_PUSH" = "yes" ]; then
          DO_PUSH=true
        elif [ "$AUTO_PUSH" != "no" ] && [ "$PARENT_BRANCH" != "HEAD" ]; then
          confirm_action "Push '${PARENT_BRANCH}' to origin?" "n" && DO_PUSH=true
        fi

        if [ "$DO_PUSH" = true ]; then
          git -C "$PARENT_ROOT" push origin "$PARENT_BRANCH"
          ok "Pushed '${PARENT_BRANCH}' to origin."
        fi
      else
        subinfo "Changes remain staged in '${PARENT_ROOT}' for you to commit manually."
      fi
    fi
  fi

  info "Upgrade Complete"
  ok "Upgraded ${PREV_BRANCH:-${PREV_TAG:-$PREV_SHORT}} -> ${CHECKOUT_REF} (${TARGET_SHORT})"
  subinfo "Rollback available via: ./nodewave/manage.sh upgrade --rollback"
}
