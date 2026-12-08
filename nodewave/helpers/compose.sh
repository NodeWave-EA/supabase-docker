#!/usr/bin/env bash
# Compose overlay profile management, interactive service logs, and health diagnostics.

# Insert a compose overlay before nodewave / instance overrides so nodewave takes precedence
compose_chain_add() {
  local current="$1" file="$2"
  awk -v f="$file" '
    BEGIN { inserted = 0 }
    {
      if (!inserted && ($0 ~ /\.nodewave\.yml$/ || $0 == "docker-compose.instance.yml")) {
        print f
        inserted = 1
      }
      print
    }
    END {
      if (!inserted) print f
    }
  ' <<<"$(printf '%s\n' "$current" | tr ':' '\n')" | paste -sd: -
}

compose_chain_remove() {
  local current="$1" file="$2"
  printf '%s\n' "$current" | tr ':' '\n' | grep -vxF "$file" | paste -sd: -
}

resolve_overlay_filename() {
  local raw="$1"
  [[ "$raw" == docker-compose.* ]] || raw="docker-compose.${raw}.yml"
  printf '%s\n' "$raw"
}

print_profile_status() {
  local current="$1"
  echo "Active COMPOSE_FILE chain (top -> bottom precedence):"
  printf '%s\n' "$current" | tr ':' '\n' | nl -w2 -s'. '
  echo ""
  echo "Available compose overlays in repo:"
  local ov active_mark
  for ov in docker-compose.*.yml; do
    [ -f "$ov" ] || continue
    case ":$current:" in
    *":$ov:"*) active_mark=" [enabled]" ;;
    *) active_mark="" ;;
    esac
    printf '  - %s%s\n' "$ov" "$active_mark"
  done
}

cmd_profile_interactive() {
  local CURRENT
  CURRENT=$(env_get "COMPOSE_FILE")
  [ -z "$CURRENT" ] && CURRENT="docker-compose.yml"

  local OVERLAYS=()
  local ov
  for ov in docker-compose.*.yml; do
    [ -f "$ov" ] || continue
    OVERLAYS+=("$ov")
  done

  [ "${#OVERLAYS[@]}" -gt 0 ] || die "No docker-compose.*.yml overlay files found in repository."

  while true; do
    CURRENT=$(env_get "COMPOSE_FILE")
    [ -z "$CURRENT" ] && CURRENT="docker-compose.yml"

    info "Compose Overlays Manager"
    echo "Active chain: ${CURRENT}"
    echo ""
    for i in "${!OVERLAYS[@]}"; do
      local f="${OVERLAYS[$i]}"
      local state="[ ]"
      case ":$CURRENT:" in
      *":$f:"*) state="[x]" ;;
      esac
      printf '    [%2d] %s %s\n' $((i + 1)) "$state" "$f"
    done
    echo ""
    echo "    Enter number(s) to toggle (e.g. '11' or '2,11'), 'done' to finish, or 'q' to quit:"
    printf '    Selection: '
    local sel
    read -r sel

    case "$sel" in
    "" | done | DONE | q | Q | exit | quit)
      break
      ;;
    *)
      local changed=false
      local IFS=','
      for tok in $sel; do
        tok=$(printf '%s' "$tok" | tr -d ' ')
        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#OVERLAYS[@]}" ]; then
          local chosen="${OVERLAYS[$((tok - 1))]}"
          case ":$CURRENT:" in
          *":$chosen:"*)
            CURRENT=$(compose_chain_remove "$CURRENT" "$chosen")
            echo "    Disabled '${chosen}'"
            changed=true
            ;;
          *)
            CURRENT=$(compose_chain_add "$CURRENT" "$chosen")
            echo "    Enabled '${chosen}'"
            changed=true
            ;;
          esac
        else
          warn "Invalid selection '${tok}'"
        fi
      done
      if [ "$changed" = true ]; then
        env_set "COMPOSE_FILE" "$CURRENT"
      fi
      ;;
    esac
  done

  echo ""
  echo "Final COMPOSE_FILE chain: $(env_get "COMPOSE_FILE")"
  if confirm_action "Apply Compose changes now ('./nodewave/manage.sh start')?" "n"; then
    sh run.sh start
  else
    echo "Run './nodewave/manage.sh start' when ready to apply."
  fi
}

# --- Command: profile -------------------------------------------------------

cmd_profile() {
  require_env
  local ACTION=""
  local NAME=""

  while [ $# -gt 0 ]; do
    case "$1" in
    -y | --yes)
      AUTO_YES=true
      shift
      ;;
    -h | --help | help)
      cat <<'EOF'
Usage: ./nodewave/manage.sh profile [list | add <name> | remove <name>] [-y|--yes]

Run with no arguments to open the interactive Compose overlay manager.
Overlays are automatically ordered before *.nodewave.yml so Nodewave overrides
always take precedence.
EOF
      return 0
      ;;
    *)
      if [ -z "$ACTION" ]; then
        ACTION="$1"
      elif [ -z "$NAME" ]; then
        NAME="$1"
      else
        die "Unexpected argument '$1' for profile."
      fi
      shift
      ;;
    esac
  done

  local CURRENT
  CURRENT=$(env_get "COMPOSE_FILE")
  [ -z "$CURRENT" ] && CURRENT="docker-compose.yml"

  if [ -z "$ACTION" ]; then
    if [ "$AUTO_YES" = false ] && [ -t 0 ]; then
      cmd_profile_interactive
      return 0
    else
      ACTION="list"
    fi
  fi

  case "$ACTION" in
  list | ls | status)
    print_profile_status "$CURRENT"
    ;;
  add | enable)
    if [ -z "$NAME" ]; then
      [ "$AUTO_YES" = false ] && [ -t 0 ] || die "Specify an overlay name or filename (e.g. pg17, rustfs, s3, kong, logs)."
      cmd_profile_interactive
      return 0
    fi
    local FILE
    FILE=$(resolve_overlay_filename "$NAME")
    [ -f "$FILE" ] || die "Overlay file '$FILE' does not exist."
    case ":$CURRENT:" in
    *":$FILE:"*) echo "'$FILE' is already enabled." ;;
    *)
      local UPDATED
      UPDATED=$(compose_chain_add "$CURRENT" "$FILE")
      env_set "COMPOSE_FILE" "$UPDATED"
      echo "Enabled '$FILE' (${UPDATED})."
      if confirm_action "Apply Compose changes now ('./nodewave/manage.sh start')?" "n"; then
        sh run.sh start
      else
        echo "Run './nodewave/manage.sh start' when ready to apply."
      fi
      ;;
    esac
    ;;
  remove | rm | del | delete | disable | renove)
    if [ -z "$NAME" ]; then
      [ "$AUTO_YES" = false ] && [ -t 0 ] || die "Specify an overlay name or filename to remove."
      cmd_profile_interactive
      return 0
    fi
    local FILE
    FILE=$(resolve_overlay_filename "$NAME")
    [ "$FILE" != "docker-compose.yml" ] || die "Cannot remove base docker-compose.yml."
    case ":$CURRENT:" in
    *":$FILE:"*)
      local UPDATED
      UPDATED=$(compose_chain_remove "$CURRENT" "$FILE")
      env_set "COMPOSE_FILE" "$UPDATED"
      echo "Removed '$FILE' (${UPDATED})."
      if confirm_action "Apply Compose changes now ('./nodewave/manage.sh start')?" "n"; then
        sh run.sh start
      else
        echo "Run './nodewave/manage.sh start' when ready to apply."
      fi
      ;;
    *)
      echo "'$FILE' is not currently enabled in COMPOSE_FILE."
      ;;
    esac
    ;;
  *)
    die "Usage: ./nodewave/manage.sh profile [list | add <name> | remove <name>]"
    ;;
  esac
}

# --- Command: logs ----------------------------------------------------------

cmd_logs() {
  require_env
  if [ $# -gt 0 ] || [ "$AUTO_YES" = true ] || [ ! -t 0 ]; then
    docker compose logs -f --tail=100 "$@"
    return 0
  fi

  local SERVICES=()
  while IFS= read -r svc; do
    [ -n "$svc" ] && SERVICES+=("$svc")
  done < <(docker compose config --services 2>/dev/null || true)

  if [ "${#SERVICES[@]}" -eq 0 ]; then
    docker compose logs -f --tail=100
    return 0
  fi

  info "Select Service Logs to Follow"
  printf '    [ 0] All services\n'
  for i in "${!SERVICES[@]}"; do
    printf '    [%2d] %s\n' $((i + 1)) "${SERVICES[$i]}"
  done
  printf '    Choice [0]: '
  local sel
  read -r sel
  if [ -z "$sel" ] || [ "$sel" = "0" ]; then
    docker compose logs -f --tail=100
  elif [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#SERVICES[@]}" ]; then
    docker compose logs -f --tail=100 "${SERVICES[$((sel - 1))]}"
  else
    docker compose logs -f --tail=100 "$sel"
  fi
}

# --- Command: doctor --------------------------------------------------------

cmd_doctor() {
  info "Running Nodewave Supabase diagnostics"
  local ISSUES=0

  if [ -L .env ] && [ ! -e .env ]; then
    echo "[FAIL] .env is a broken symlink -> $(readlink .env)"
    return 1
  elif [ ! -f .env ]; then
    echo "[FAIL] .env file is missing (run './nodewave/manage.sh bootstrap')"
    return 1
  fi

  if [ -L .env ]; then
    echo "[ OK ] Active environment symlink: .env -> $(readlink .env)"
  else
    echo "[ OK ] .env exists (standalone file)"
  fi

  for placeholder in "your-super-secret" "this_password_is_insecure" "supabase-demo"; do
    if grep -q "$placeholder" .env; then
      echo "[WARN] Default placeholder '$placeholder' detected in active .env"
      ISSUES=$((ISSUES + 1))
    fi
  done

  if [ -n "$(env_get SUPABASE_PUBLISHABLE_KEY)" ] && [ -n "$(env_get JWT_KEYS)" ]; then
    echo "[ OK ] Asymmetric ES256 & opaque API keys configured"
  else
    echo "[WARN] Asymmetric auth keys missing (run './nodewave/manage.sh rotate-keys --auth')"
    ISSUES=$((ISSUES + 1))
  fi

  local CF
  CF=$(env_get "COMPOSE_FILE")
  for f in $(printf '%s' "$CF" | tr ':' ' '); do
    if [ ! -f "$f" ]; then
      echo "[FAIL] COMPOSE_FILE references missing file: $f"
      ISSUES=$((ISSUES + 1))
    fi
  done
  echo "[ OK ] COMPOSE_FILE chain verified ($CF)"

  if git diff --quiet docker-compose.yml run.sh update.sh 2>/dev/null; then
    echo "[ OK ] Upstream core files are unmodified"
  else
    echo "[WARN] Local modifications detected in upstream core files (docker-compose.yml / run.sh / update.sh)"
    ISSUES=$((ISSUES + 1))
  fi

  echo ""
  sh run.sh status || true
  echo ""
  [ "$ISSUES" -eq 0 ] && echo "All checks passed." || warn "Completed with $ISSUES warning(s)."
}
