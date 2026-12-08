#!/usr/bin/env bash
set -euo pipefail

NODEWAVE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${NODEWAVE_DIR}/.." && pwd)"
HELPERS_DIR="${NODEWAVE_DIR}/helpers"
cd "$REPO_ROOT"

# Global auto-approve flag (-y / --yes)
AUTO_YES=false

# Load modular helper libraries
# shellcheck source=helpers/common.sh
source "${HELPERS_DIR}/common.sh"
# shellcheck source=helpers/env.sh
source "${HELPERS_DIR}/env.sh"
# shellcheck source=helpers/compose.sh
source "${HELPERS_DIR}/compose.sh"
# shellcheck source=helpers/bootstrap.sh
source "${HELPERS_DIR}/bootstrap.sh"
# shellcheck source=helpers/backup.sh
source "${HELPERS_DIR}/backup.sh"
# shellcheck source=helpers/upgrade.sh
source "${HELPERS_DIR}/upgrade.sh"

# --- Interactive Main Menu --------------------------------------------------

interactive_menu() {
  while true; do
    local active_label="missing (.env not found)"
    if [ -L .env ]; then
      active_label=".env -> $(readlink .env)"
    elif [ -f .env ]; then
      active_label=".env (standalone)"
    fi

    info "Nodewave Supabase Management Menu"
    echo "    Active Env: ${active_label}"
    echo ""
    echo "    [ 1] bootstrap       First-clone environment & key setup"
    echo "    [ 2] use             Switch active .env profile"
    echo "    [ 3] profile         Toggle Compose overlays (rustfs, pg17, caddy, etc.)"
    echo "    [ 4] env             View / export unified client credentials"
    echo "    [ 5] apply-overrides Re-apply .env.nodewave overrides in place"
    echo "    [ 6] rotate-keys     Rotate API, ES256 auth, or DB passwords"
    echo "    [ 7] start           Start Supabase containers"
    echo "    [ 8] stop            Stop Supabase containers"
    echo "    [ 9] restart         Restart Supabase containers"
    echo "    [10] status          Show container health & ports"
    echo "    [11] logs            Follow container logs"
    echo "    [12] backup          Create database & Vault key backup"
    echo "    [13] upgrade         Upgrade Supabase version"
    echo "    [14] doctor          Run configuration & health diagnostics"
    echo "    [ 0] exit"
    echo ""
    printf "    Select action [0-14]: "
    local choice
    read -r choice
    case "$choice" in
      0 | q | Q | exit | quit) return 0 ;;
      1 | bootstrap) cmd_bootstrap ;;
      2 | use) cmd_use ;;
      3 | profile) cmd_profile ;;
      4 | env) cmd_env ;;
      5 | apply-overrides) cmd_apply_overrides ;;
      6 | rotate-keys) cmd_rotate_keys ;;
      7 | start)
        require_env
        confirm_action "Start Supabase containers?" "n" && sh run.sh start || echo "Cancelled."
        ;;
      8 | stop)
        require_env
        confirm_action "Stop Supabase containers?" "n" && sh run.sh stop || echo "Cancelled."
        ;;
      9 | restart)
        require_env
        confirm_action "Restart Supabase containers?" "n" && sh run.sh restart || echo "Cancelled."
        ;;
      10 | status) require_env && sh run.sh status ;;
      11 | logs) cmd_logs ;;
      12 | backup) cmd_backup ;;
      13 | upgrade) cmd_upgrade ;;
      14 | doctor) cmd_doctor ;;
      *) warn "Invalid selection '${choice}'." ;;
    esac
  done
}

# --- CLI Usage --------------------------------------------------------------

usage() {
  cat <<'EOF'
Nodewave Supabase Management Overlay

Usage: ./nodewave/manage.sh [command] [options] [-y|--yes]
Run with no arguments to open the interactive management menu.

Global Options:
  -y, --yes               Skip confirmation prompts and auto-approve actions

Setup & Environment Management:
  bootstrap [opts]        First-clone setup (initializes clean .env & unified .env.clients)
  use [env] [opts]        Switch active .env symlink (development, production, staging, etc.)
  env [--format <fmt>]    Print unified client env vars (env|json) [--env <name>]
  apply-overrides [opts]  Re-apply .env.nodewave overrides in place onto active .env
  rotate-keys [mode]      Rotate API keys (--api), ES256 auth keys (--auth), or DB password (--db)

Lifecycle & Operations:
  start                   Start all Supabase services (asks confirmation unless --yes)
  stop                    Stop all Supabase services (asks confirmation unless --yes)
  restart                 Restart all Supabase services (asks confirmation unless --yes)
  status                  Show service health and ports
  logs [service]          Follow container logs (interactive service picker if omitted)
  pull                    Pull container images for active COMPOSE_FILE (asks unless --yes)
  backup [opts]           Create atomic pg_dumpall + Vault key backup in backups/
  upgrade [ver] [opts]    Interactive version upgrader (standalone & submodule aware)

Overlays & Maintenance:
  profile [list|add|rm]   Manage Compose overlays (interactive toggle menu if no args)
  reassign-owner          Reassign public schema objects from supabase_admin to postgres
  upgrade-pg17            Run Postgres 15 -> 17 major version upgrade
  doctor                  Verify active .env symlink, keys, ports, and container health
  reset [--sudo]          Stop services and wipe local volumes (destructive, asks unless --yes)
EOF
}

# --- Main Dispatcher --------------------------------------------------------

FILTERED_ARGS=()
for arg in "$@"; do
  case "$arg" in
    -y | --yes) AUTO_YES=true ;;
    *) FILTERED_ARGS+=("$arg") ;;
  esac
done
set -- "${FILTERED_ARGS[@]}"

if [ $# -eq 0 ]; then
  if [ "$AUTO_YES" = false ] && [ -t 0 ]; then
    interactive_menu
    exit 0
  else
    usage
    exit 0
  fi
fi

CMD="$1"
shift

case "$CMD" in
  bootstrap | init) cmd_bootstrap "$@" ;;
  use | switch | switch-env) cmd_use "$@" ;;
  envs) cmd_use --list "$@" ;;
  env | keys | print-env) cmd_env "$@" ;;
  apply-overrides | sync-env | apply-env) cmd_apply_overrides "$@" ;;
  rotate-keys) cmd_rotate_keys "$@" ;;
  profile | profiles) cmd_profile "$@" ;;
  backup) cmd_backup "$@" ;;
  upgrade) cmd_upgrade "$@" ;;
  doctor) cmd_doctor "$@" ;;
  start | up)
    require_env
    confirm_action "Start Supabase containers?" "n" || die "Start cancelled. Pass --yes to skip confirmation."
    sh run.sh start "$@"
    ;;
  stop | down)
    require_env
    confirm_action "Stop Supabase containers?" "n" || die "Stop cancelled. Pass --yes to skip confirmation."
    sh run.sh stop "$@"
    ;;
  restart)
    require_env
    confirm_action "Restart Supabase containers?" "n" || die "Restart cancelled. Pass --yes to skip confirmation."
    sh run.sh restart "$@"
    ;;
  status | ps)
    require_env
    sh run.sh status "$@"
    ;;
  logs) cmd_logs "$@" ;;
  pull)
    require_env
    confirm_action "Pull container images for active COMPOSE_FILE?" "n" || die "Pull cancelled. Pass --yes to skip confirmation."
    sh run.sh pull "$@"
    ;;
  reassign-owner)
    require_env
    confirm_action "Reassign public schema objects from supabase_admin to postgres?" "n" || die "Cancelled. Pass --yes to skip confirmation."
    sh ./utils/reassign-owner.sh "$@"
    ;;
  upgrade-pg17)
    require_env
    confirm_action "Run Postgres 15 -> 17 major version upgrade?" "n" || die "Cancelled. Pass --yes to skip confirmation."
    sudo bash ./utils/upgrade-pg17.sh "$@"
    ;;
  reset)
    require_env
    USE_SUDO=false
    RESET_ARGS=()
    for arg in "$@"; do
      case "$arg" in
        --sudo) USE_SUDO=true ;;
        *) RESET_ARGS+=("$arg") ;;
      esac
    done
    confirm_action "DESTRUCTIVE: Stop services and wipe all local volumes/data?" "n" || die "Reset cancelled. Pass --yes to skip confirmation."
    if [ "$USE_SUDO" = true ]; then
      sudo sh reset.sh "${RESET_ARGS[@]}"
    else
      sh reset.sh "${RESET_ARGS[@]}"
    fi
    ;;
  -h | --help | help) usage ;;
  *) die "Unknown command '$CMD'. Run './nodewave/manage.sh --help' for usage." ;;
esac
