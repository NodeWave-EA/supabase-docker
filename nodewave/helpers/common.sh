#!/usr/bin/env bash
# Shared logging, prompt helpers, safe .env read/write, and git exclude management.

if [ -t 1 ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
else
  C_RESET=""
  C_BOLD=""
  C_DIM=""
  C_CYAN=""
  C_GREEN=""
  C_YELLOW=""
  C_RED=""
fi

die() {
  printf '\n%sError:%s %s\n' "$C_BOLD$C_RED" "$C_RESET" "$*" >&2
  exit 1
}
info() { printf '\n%s==> %s%s\n' "$C_BOLD$C_CYAN" "$*" "$C_RESET"; }
subinfo() { printf '    %s\n' "$*"; }
ok() { printf '    %s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%sWarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }

# Prompt for confirmation; --yes overrides and auto-approves.
# Without a TTY and without --yes, defaults safely to "no".
confirm_action() {
  local prompt="$1" default="${2:-n}" reply
  if [ "${AUTO_YES:-false}" = true ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    return 1
  fi
  if [ "$default" = "y" ]; then
    printf '%s %s[Y/n]%s: ' "$prompt" "$C_BOLD" "$C_RESET"
  else
    printf '%s %s[y/N]%s: ' "$prompt" "$C_BOLD" "$C_RESET"
  fi
  read -r reply
  [ -z "$reply" ] && reply="$default"
  case "$reply" in
  [Yy]*) return 0 ;;
  *) return 1 ;;
  esac
}

# Normalize shorthand environment names (dev -> development, prod -> production)
normalize_env_name() {
  local raw="${1#.env.}"
  case "$raw" in
  dev | development) printf 'development\n' ;;
  prod | production) printf 'production\n' ;;
  stage | staging) printf 'staging\n' ;;
  test | testing) printf 'test\n' ;;
  local) printf 'local\n' ;;
  *) printf '%s\n' "$raw" ;;
  esac
}

# Resolve symlinks to the underlying target file path (macOS & Linux compatible)
resolve_env_file() {
  local f="${1:-.env}"
  local target dir
  while [ -L "$f" ]; do
    target=$(readlink "$f")
    if [[ "$target" = /* ]]; then
      f="$target"
    else
      dir=$(dirname "$f")
      f="${dir}/${target}"
    fi
  done
  printf '%s\n' "$f"
}

# Return active environment name if .env is a symlink to .env.<name>
active_env_name() {
  if [ -L .env ]; then
    local target
    target=$(basename "$(readlink .env)")
    if [[ "$target" == .env.* ]]; then
      printf '%s\n' "${target#.env.}"
      return 0
    fi
  fi
  return 1
}

# Safely read a KEY=VALUE from an env file without executing shell substitutions
env_get() {
  local key="$1" file="${2:-.env}"
  [ -f "$file" ] || return 0
  awk -v k="$key" '
    index($0, k "=") == 1 {
      val = substr($0, length(k) + 2)
      sub(/\r$/, "", val)
    }
    END { print val }
  ' "$file"
}

# Set or append KEY=VALUE in .env safely while preserving symlinks
env_set() {
  local key="$1" val="$2" file="${3:-.env}"
  local target tmp
  target=$(resolve_env_file "$file")
  tmp=$(mktemp "$(dirname "$target")/.env.tmp.XXXXXX")

  awk -v k="$key" -v v="$val" '
    BEGIN { found = 0 }
    index($0, k "=") == 1 {
      print k "=" v
      found = 1
      next
    }
    { print }
    END {
      if (!found) print k "=" v
    }
  ' "$target" >"$tmp"

  chmod 600 "$tmp" 2>/dev/null || true
  mv "$tmp" "$target"
}

# Ensure .env.nodewave.<profile> (or standalone .env.nodewave) exists and symlink .env.nodewave -> .env.nodewave.<profile>
ensure_nodewave_override_file() {
  local profile="${1:-}"
  local create_mode="${2:-prompt}" # prompt | force
  local link_active="${3:-true}"   # true | false

  # Migrate an existing standalone .env.nodewave file into .env.nodewave.<profile> when using named profiles
  if [ -n "$profile" ] && [ -f .env.nodewave ] && [ ! -L .env.nodewave ]; then
    local prof_target=".env.nodewave.${profile}"
    if [ ! -e "$prof_target" ]; then
      mv .env.nodewave "$prof_target"
      chmod 600 "$prof_target" 2>/dev/null || true
      subinfo "Migrated standalone .env.nodewave -> ${prof_target}"
    else
      local ov_bak=".env.nodewave.backup.$(date -u +%Y%m%dT%H%M%SZ)"
      mv .env.nodewave "$ov_bak"
      warn "Backed up standalone .env.nodewave to ${ov_bak}"
    fi
  fi

  local target_ov=".env.nodewave"
  [ -n "$profile" ] && target_ov=".env.nodewave.${profile}"

  if [ ! -f "$target_ov" ]; then
    local should_create=false
    if [ "$create_mode" = "force" ]; then
      should_create=true
    elif confirm_action "No ${target_ov} override file found. Create ${target_ov} from template to customize Nodewave settings?" "y"; then
      should_create=true
    fi

    if [ "$should_create" = true ]; then
      [ -L "$target_ov" ] && rm -f "$target_ov"
      if [ -f ".env.nodewave.example" ]; then
        cp ".env.nodewave.example" "$target_ov"
        ok "Created ${target_ov} from .env.nodewave.example"
      else
        cat >"$target_ov" <<EOF
# Nodewave Supabase Environment Overrides${profile:+ (${profile})}
# Variables defined here are applied in place onto your active .env file.
EOF
        ok "Created ${target_ov}"
      fi
      chmod 600 "$target_ov" 2>/dev/null || true
    fi
  fi

  if [ -n "$profile" ] && [ "$link_active" = true ] && [ -f "$target_ov" ]; then
    ln -sfn "$target_ov" .env.nodewave
    subinfo "Linked .env.nodewave -> ${target_ov}"
  fi
}

# Apply KEY=VALUE overrides from .env.nodewave.<profile> (or .env.nodewave) in place
apply_nodewave_env_overrides() {
  local target_file="${1:-.env}"
  local profile="${2:-}"
  local override_files=()

  if [ -n "$profile" ]; then
    if [ -f ".env.nodewave.${profile}" ]; then
      override_files+=(".env.nodewave.${profile}")
    elif [ -f ".env.nodewave" ]; then
      override_files+=(".env.nodewave")
    fi
  elif [ -f ".env.nodewave" ]; then
    override_files+=(".env.nodewave")
  fi

  local applied=0
  local ov_file line key val
  for ov_file in "${override_files[@]}"; do
    [ -f "$ov_file" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      # Skip blank lines and comments
      [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
      # Strip optional leading 'export '
      line="${line#export }"
      [[ "$line" == *=* ]] || continue

      key="${line%%=*}"
      val="${line#*=}"
      # Trim whitespace around key
      key=$(printf '%s' "$key" | tr -d '[:space:]')
      [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue

      env_set "$key" "$val" "$target_file"
      applied=$((applied + 1))
    done <"$ov_file"
  done

  if [ "$applied" -gt 0 ]; then
    subinfo "Applied ${applied} Nodewave override(s) into $(resolve_env_file "$target_file")"
  fi
}

# Run upstream scripts that use `sed -i.old ... .env` without breaking .env symlinks
run_upstream_env_mutator() {
  local link_target="" real_target=""
  if [ -L .env ]; then
    link_target=$(readlink .env)
    real_target=$(resolve_env_file .env)
    rm -f .env
    cp -a "$real_target" .env
  fi

  "$@"

  rm -f .env.old docker-compose.yml.old
  if [ -n "$link_target" ]; then
    chmod 600 .env 2>/dev/null || true
    mv .env "$real_target"
    ln -sfn "$link_target" .env
  fi
}

ensure_git_excludes() {
  local target_repo="${1:-$REPO_ROOT}"
  local git_dir
  git_dir=$(git -C "$target_repo" rev-parse --git-dir 2>/dev/null || true)
  [ -n "$git_dir" ] || return 0
  [[ "$git_dir" = /* ]] || git_dir="${target_repo}/${git_dir}"
  mkdir -p "${git_dir}/info"

  for pattern in \
    ".env" \
    ".env.development" \
    ".env.production" \
    ".env.staging" \
    ".env.local" \
    ".env.nodewave" \
    ".env.nodewave.*" \
    ".env.clients" \
    ".env.clients.*" \
    ".nodewave-upgrade-state" \
    "docker-compose.instance.yml" \
    "backups/"; do
    if ! grep -qxF "$pattern" "${git_dir}/info/exclude" 2>/dev/null; then
      echo "$pattern" >>"${git_dir}/info/exclude"
    fi
  done
}

require_env() {
  if [ -L .env ] && [ ! -e .env ]; then
    die ".env is a broken symlink pointing to '$(readlink .env)'. Run './nodewave/manage.sh use' to switch to a valid environment."
  fi
  [ -f .env ] || die ".env not found. Run './nodewave/manage.sh bootstrap' first."
}
