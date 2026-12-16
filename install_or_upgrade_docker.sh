#!/usr/bin/env bash
# ==============================================================================
# Air-Gapped Ubuntu Docker CE Safe Installer / Migrator / Upgrader
#
# Supports:
#   1. Fresh offline Docker CE installation
#   2. Safe migration from Ubuntu distro packages (docker.io, containerd,
#      runc, docker-compose-v2) -> upstream Docker CE (preserving /var/lib/docker)
#   3. In-place Docker CE upgrade / update (preserving images, volumes, configs)
#
# Usage:
#   ./install_or_upgrade_docker.sh [options]
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_DEB_DIR="${SCRIPT_DIR}/offline-packages"
DEB_DIR=""
DRY_RUN="false"
AUTO_YES="false"
WITH_ROOTLESS=""   # "", "true", "false"
INCLUDE_EXTRAS=""  # "", "true", "false"
STOP_TIMEOUT=30

CORE_PKGS=(
  "containerd.io"
  "docker-ce-cli"
  "docker-ce"
  "docker-buildx-plugin"
  "docker-compose-plugin"
)

LEGACY_UBUNTU_PKGS=(
  "docker.io"
  "docker-compose-v2"
  "containerd"
  "runc"
  "docker-cli"
)

# Terminal colors (disabled if not a TTY)
if [[ -t 1 ]]; then
  BOLD='\033[1m'
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  NC='\033[0m'
else
  BOLD=''
  GREEN=''
  BLUE=''
  YELLOW=''
  RED=''
  NC=''
fi

LOG_FILE=""
BACKUP_DIR=""

log_info()    { printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "$*"; }
log_ok()      { printf '%b[OK]%b %s\n' "$GREEN" "$NC" "$*"; }
log_warn()    { printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$*"; }
log_err()     { printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$*" >&2; }
die()         { log_err "$*"; exit 1; }

usage() {
  cat <<'EOF'
Usage: install_or_upgrade_docker.sh [OPTIONS]

Safely install, migrate (docker.io -> docker-ce), or upgrade Docker CE on an
air-gapped Ubuntu server using offline .deb packages.

Options:
  -d, --dir <path>         Directory containing offline .deb files
                           (default: ./offline-packages, or script directory)
  -n, --dry-run            Run all discovery, integrity, dependency, collision,
                           and plan checks without modifying the system
  --with-rootless          Install docker-ce-rootless-extras if present
  --without-rootless       Skip docker-ce-rootless-extras
  --include-extras         Include extra plugins (e.g. model/offload/sbx/secrets)
  --no-extras              Skip extra plugins (default in non-interactive mode)
  -y, --yes                Skip interactive confirmation prompts
  -h, --help               Show this help message
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--dir)
        [[ $# -ge 2 ]] || die "Missing argument for $1"
        DEB_DIR="$2"
        shift 2
        ;;
      -n|--dry-run)
        DRY_RUN="true"
        shift
        ;;
      --with-rootless)
        WITH_ROOTLESS="true"
        shift
        ;;
      --without-rootless)
        WITH_ROOTLESS="false"
        shift
        ;;
      --include-extras)
        INCLUDE_EXTRAS="true"
        shift
        ;;
      --no-extras)
        INCLUDE_EXTRAS="false"
        shift
        ;;
      -y|--yes)
        AUTO_YES="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help for usage)"
        ;;
    esac
  done
}

prompt_yes_no() {
  local prompt="$1"
  local default="${2:-n}" # y or n
  local reply=""

  if [[ "$AUTO_YES" == "true" ]]; then
    [[ "$default" == "y" ]]
    return $?
  fi

  if [[ ! -r /dev/tty ]]; then
    die "Interactive prompt required but no TTY is available. Re-run with ssh -t or pass -y."
  fi

  while true; do
    if [[ "$default" == "y" ]]; then
      printf '%s [Y/n]: ' "$prompt" >/dev/tty
    else
      printf '%s [y/N]: ' "$prompt" >/dev/tty
    fi
    IFS= read -r reply </dev/tty || reply=""
    reply="${reply:-$default}"
    case "${reply,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *)     printf 'Please answer y or n.\n' >/dev/tty ;;
    esac
  done
}

resolve_deb_dir() {
  if [[ -n "$DEB_DIR" ]]; then
    [[ -d "$DEB_DIR" ]] || die "Package directory does not exist: $DEB_DIR"
    DEB_DIR="$(cd "$DEB_DIR" && pwd)"
    return 0
  fi

  if [[ -d "$DEFAULT_DEB_DIR" ]] && compgen -G "${DEFAULT_DEB_DIR}/*.deb" >/dev/null; then
    DEB_DIR="$DEFAULT_DEB_DIR"
  elif compgen -G "${SCRIPT_DIR}/*.deb" >/dev/null; then
    DEB_DIR="$SCRIPT_DIR"
  else
    die "No .deb packages found in '${DEFAULT_DEB_DIR}' or '${SCRIPT_DIR}'. Place offline .deb packages in '${DEFAULT_DEB_DIR}' or pass --dir <path>."
  fi
}

get_pkg_status() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true
}

get_pkg_version() {
  dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true
}

is_pkg_installed() {
  local status
  status="$(get_pkg_status "$1")"
  case "$status" in
    "install ok installed"|"hold ok installed") return 0 ;;
    *) return 1 ;;
  esac
}

is_pkg_present_in_dpkg() {
  local status
  status="$(get_pkg_status "$1")"
  case "$status" in
    "install ok "*|"hold ok "*) return 0 ;;
    *) return 1 ;;
  esac
}

map_dpkg_op() {
  case "$1" in
    ">>") echo "gt" ;;
    ">=") echo "ge" ;;
    "=")  echo "eq" ;;
    "<=") echo "le" ;;
    "<<") echo "lt" ;;
    ">")  echo "gt" ;;
    "<")  echo "lt" ;;
    *)    return 1 ;;
  esac
}

# Global arrays populated during discovery/selection
declare -A DEB_BY_PKG=()
declare -A DEB_VER_BY_PKG=()
declare -A DEB_ARCH_BY_PKG=()
declare -A DEB_PROV_BY_PKG=()
declare -a SELECTED_PKGS=()
declare -a SELECTED_DEBS=()
declare -a EXTRA_PKGS=()
HOST_ARCH=""
HOST_CODENAME=""
HOST_OS_PRETTY=""
UPGRADE_MODE=""  # fresh | migrate | upgrade

check_host_environment() {
  command -v dpkg >/dev/null 2>&1 || die "dpkg not found; this script supports Debian/Ubuntu hosts only."
  command -v dpkg-deb >/dev/null 2>&1 || die "dpkg-deb not found."
  command -v systemctl >/dev/null 2>&1 || die "systemctl not found."

  HOST_ARCH="$(dpkg --print-architecture)"
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    HOST_CODENAME="${VERSION_CODENAME:-unknown}"
    HOST_OS_PRETTY="${PRETTY_NAME:-Ubuntu}"
  else
    HOST_CODENAME="unknown"
    HOST_OS_PRETTY="Linux"
  fi

  if [[ "${ID:-}" != "ubuntu" && "${ID_LIKE:-}" != *"ubuntu"* && "${ID_LIKE:-}" != *"debian"* ]]; then
    log_warn "Detected OS '${ID:-unknown}' (${HOST_OS_PRETTY}); this script is designed for Ubuntu."
  fi

  # Check free disk space on / (require >= 1.5 GB = 1572864 KB)
  local avail_kb
  avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  if [[ "$avail_kb" -lt 1572864 ]]; then
    die "Insufficient free space on / (${avail_kb} KB available, need >= 1572864 KB)."
  fi
}

discover_debs() {
  log_info "Scanning offline packages in: ${DEB_DIR}"
  local f pkg ver arch prov
  local -a deb_files=()
  shopt -s nullglob
  deb_files=("${DEB_DIR}"/*.deb)
  shopt -u nullglob

  [[ "${#deb_files[@]}" -gt 0 ]] || die "No .deb files found in ${DEB_DIR}"

  for f in "${deb_files[@]}"; do
    # Verify archive structure before reading metadata
    dpkg-deb --ctrl-tarfile "$f" >/dev/null 2>&1 || die "Corrupt control archive in $(basename "$f")"
    dpkg-deb --fsys-tarfile "$f" | tar -t >/dev/null 2>&1 || die "Corrupt data archive in $(basename "$f")"

    pkg="$(dpkg-deb -f "$f" Package)"
    ver="$(dpkg-deb -f "$f" Version)"
    arch="$(dpkg-deb -f "$f" Architecture)"
    prov="$(dpkg-deb -f "$f" Provides 2>/dev/null || true)"

    [[ -n "$pkg" && -n "$ver" && -n "$arch" ]] || die "Invalid .deb metadata in $(basename "$f")"

    if [[ "$arch" != "$HOST_ARCH" && "$arch" != "all" ]]; then
      die "Package $(basename "$f") has architecture '$arch', which does not match host architecture '$HOST_ARCH'."
    fi

    if [[ "$ver" == *"~ubuntu."* && "$HOST_CODENAME" != "unknown" && "$ver" != *"~${HOST_CODENAME}"* ]]; then
      log_warn "Package $(basename "$f") version '${ver}' does not appear to match Ubuntu codename '${HOST_CODENAME}'."
    fi

    if [[ -n "${DEB_BY_PKG[$pkg]:-}" ]]; then
      die "Duplicate .deb files found for package '$pkg' in ${DEB_DIR}: '$(basename "${DEB_BY_PKG[$pkg]}")' and '$(basename "$f")'. Keep only one version per package."
    fi

    DEB_BY_PKG["$pkg"]="$f"
    DEB_VER_BY_PKG["$pkg"]="$ver"
    DEB_ARCH_BY_PKG["$pkg"]="$arch"
    DEB_PROV_BY_PKG["$pkg"]="$prov"
  done

  log_ok "Verified archive integrity of ${#deb_files[@]} .deb file(s)."

  # Ensure all 5 required core packages are present
  local missing_core=()
  for pkg in "${CORE_PKGS[@]}"; do
    if [[ -z "${DEB_BY_PKG[$pkg]:-}" ]]; then
      missing_core+=("$pkg")
    fi
  done
  if [[ "${#missing_core[@]}" -gt 0 ]]; then
    die "Missing required core Docker CE package(s) in ${DEB_DIR}: ${missing_core[*]}"
  fi
}

select_packages() {
  SELECTED_PKGS=("${CORE_PKGS[@]}")

  # Handle optional docker-ce-rootless-extras
  if [[ -n "${DEB_BY_PKG[docker-ce-rootless-extras]:-}" ]]; then
    local add_rootless="false"
    if [[ "$WITH_ROOTLESS" == "true" ]]; then
      add_rootless="true"
    elif [[ "$WITH_ROOTLESS" == "false" ]]; then
      add_rootless="false"
    elif [[ "$AUTO_YES" == "true" ]]; then
      add_rootless="true"
    else
      if prompt_yes_no "Include recommended 'docker-ce-rootless-extras' (${DEB_VER_BY_PKG[docker-ce-rootless-extras]})?" "y"; then
        add_rootless="true"
      fi
    fi
    if [[ "$add_rootless" == "true" ]]; then
      SELECTED_PKGS+=("docker-ce-rootless-extras")
    fi
  fi

  # Identify any extra packages (e.g. docker-model-plugin, docker-sbx, docker-secrets-engine*)
  local pkg
  EXTRA_PKGS=()
  for pkg in "${!DEB_BY_PKG[@]}"; do
    case "$pkg" in
      containerd.io|docker-ce-cli|docker-ce|docker-buildx-plugin|docker-compose-plugin|docker-ce-rootless-extras)
        continue
        ;;
      *)
        EXTRA_PKGS+=("$pkg")
        ;;
    esac
  done

  if [[ "${#EXTRA_PKGS[@]}" -gt 0 ]]; then
    IFS=$'\n' EXTRA_PKGS=($(sort <<<"${EXTRA_PKGS[*]}"))
    unset IFS

    local add_extras="false"
    if [[ "$INCLUDE_EXTRAS" == "true" ]]; then
      add_extras="true"
    elif [[ "$INCLUDE_EXTRAS" == "false" || "$AUTO_YES" == "true" ]]; then
      add_extras="false"
    else
      printf '\n'
      log_info "Additional non-core Docker packages found in ${DEB_DIR}:"
      for pkg in "${EXTRA_PKGS[@]}"; do
        printf '  - %s (%s)\n' "$pkg" "${DEB_VER_BY_PKG[$pkg]}"
        if [[ "$pkg" == "docker-secrets-engine-plugins" ]]; then
          log_warn "  Note: 'docker-secrets-engine-plugins' modifies /etc/docker/daemon.json (nri-opts.enable) during post-install."
        fi
      done
      if prompt_yes_no "Install these ${#EXTRA_PKGS[@]} extra plugin package(s) as well?" "n"; then
        add_extras="true"
      fi
    fi

    if [[ "$add_extras" == "true" ]]; then
      SELECTED_PKGS+=("${EXTRA_PKGS[@]}")
    fi
  fi

  SELECTED_DEBS=()
  for pkg in "${SELECTED_PKGS[@]}"; do
    SELECTED_DEBS+=("${DEB_BY_PKG[$pkg]}")
  done
}

# Check whether a single dependency token (e.g. "libc6 (>= 2.38)") is satisfied
is_dep_alt_satisfied() {
  local alt="$1"
  local dep_pkg="" op="" req_ver="" dpkg_op=""

  # Trim whitespace
  alt="$(printf '%s' "$alt" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -n "$alt" ]] || return 0

  local re_ver='^([a-zA-Z0-9.+_-]+)(:[a-zA-Z0-9_-]+)?[[:space:]]*\(([><=]+)[[:space:]]*([^)]+)\)$'
  local re_plain='^([a-zA-Z0-9.+_-]+)(:[a-zA-Z0-9_-]+)?$'

  if [[ "$alt" =~ $re_ver ]]; then
    dep_pkg="${BASH_REMATCH[1]}"
    op="${BASH_REMATCH[3]}"
    req_ver="${BASH_REMATCH[4]}"
    dpkg_op="$(map_dpkg_op "$op")" || return 1
  elif [[ "$alt" =~ $re_plain ]]; then
    dep_pkg="${BASH_REMATCH[1]}"
  else
    log_warn "Could not parse dependency expression '$alt'; letting dpkg validate it."
    return 0
  fi

  # 1. Check against selected .deb batch first
  local sel_pkg sel_ver prov_list prov_item
  for sel_pkg in "${SELECTED_PKGS[@]}"; do
    if [[ "$sel_pkg" == "$dep_pkg" ]]; then
      sel_ver="${DEB_VER_BY_PKG[$sel_pkg]}"
      if [[ -z "$op" ]]; then
        return 0
      fi
      dpkg --compare-versions "$sel_ver" "$dpkg_op" "$req_ver" && return 0
    fi
    prov_list="${DEB_PROV_BY_PKG[$sel_pkg]:-}"
    if [[ -n "$prov_list" && -z "$op" ]]; then
      IFS=',' read -r -a prov_arr <<<"$prov_list"
      for prov_item in "${prov_arr[@]}"; do
        prov_item="$(printf '%s' "$prov_item" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]]*(.*//')"
        if [[ "$prov_item" == "$dep_pkg" ]]; then
          return 0
        fi
      done
    fi
  done

  # 2. Check installed package on host
  if is_pkg_installed "$dep_pkg"; then
    if [[ -z "$op" ]]; then
      return 0
    fi
    local inst_ver
    inst_ver="$(get_pkg_version "$dep_pkg")"
    dpkg --compare-versions "$inst_ver" "$dpkg_op" "$req_ver" && return 0
  fi

  # 3. Fallback: virtual package provided by an installed host package (unversioned)
  if [[ -z "$op" ]]; then
    if dpkg-query -W -f='${Status}\t${Provides}\n' 2>/dev/null | \
       awk -F'\t' -v target="$dep_pkg" '
         ($1 == "install ok installed" || $1 == "hold ok installed") && $2 != "" {
           n = split($2, arr, ",")
           for (i = 1; i <= n; i++) {
             gsub(/^[[:space:]]+|[[:space:]]+$/, "", arr[i])
             sub(/[[:space:]]*\(.*/, "", arr[i])
             if (arr[i] == target) { found = 1; exit }
           }
         }
         END { exit(found ? 0 : 1) }
       '; then
      return 0
    fi
  fi

  return 1
}

validate_dependencies_and_collisions() {
  log_info "Validating package dependencies and file collisions..."

  local pkg f deps_raw predeps_raw combined clause alt satisfied
  local -a missing_deps=()

  for pkg in "${SELECTED_PKGS[@]}"; do
    f="${DEB_BY_PKG[$pkg]}"
    predeps_raw="$(dpkg-deb -f "$f" Pre-Depends 2>/dev/null || true)"
    deps_raw="$(dpkg-deb -f "$f" Depends 2>/dev/null || true)"
    combined="${predeps_raw}${predeps_raw:+, }${deps_raw}"
    [[ -n "$combined" ]] || continue

    IFS=',' read -r -a clauses <<<"$combined"
    for clause in "${clauses[@]}"; do
      clause="$(printf '%s' "$clause" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
      [[ -n "$clause" ]] || continue

      satisfied="false"
      IFS='|' read -r -a alts <<<"$clause"
      for alt in "${alts[@]}"; do
        if is_dep_alt_satisfied "$alt"; then
          satisfied="true"
          break
        fi
      done
      if [[ "$satisfied" != "true" ]]; then
        missing_deps+=("${pkg} -> ${clause}")
      fi
    done
  done

  if [[ "${#missing_deps[@]}" -gt 0 ]]; then
    log_err "Missing system dependencies on this air-gapped host:"
    printf '  - %s\n' "${missing_deps[@]}" >&2
    die "Resolve/copy the missing .deb dependencies before running this upgrade."
  fi
  log_ok "All Pre-Depends and Depends are satisfied."

  # Check file collisions against installed packages outside our replacement set
  local collisions=()
  local path owner owner_pkg
  for pkg in "${SELECTED_PKGS[@]}"; do
    f="${DEB_BY_PKG[$pkg]}"
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      owner="$(dpkg-query -S "$path" 2>/dev/null | head -n 1 || true)"
      if [[ -n "$owner" ]]; then
        owner_pkg="${owner%%:*}"
        case "$owner_pkg" in
          docker.io|containerd|runc|docker-compose-v2|docker-cli|containerd.io|docker-ce|docker-ce-cli|docker-buildx-plugin|docker-compose-plugin|docker-ce-rootless-extras|docker-model-plugin|docker-offload-plugin|docker-sbx|docker-secrets-engine|docker-secrets-engine-plugins)
            ;;
          *)
            collisions+=("${pkg}: ${path} (owned by ${owner})")
            ;;
        esac
      fi
    done < <(dpkg-deb -c "$f" | awk '!/^d/ {sub(/^\./, "", $6); print $6}')
  done

  if [[ "${#collisions[@]}" -gt 0 ]]; then
    log_err "Unexpected file collision(s) with non-Docker packages:"
    printf '  - %s\n' "${collisions[@]}" >&2
    die "Aborting to avoid overwriting unrelated system files."
  fi
  log_ok "Zero file collisions with non-Docker packages."
}

detect_mode() {
  local has_ubuntu_docker="false"
  local has_docker_ce="false"
  local pkg

  for pkg in "${LEGACY_UBUNTU_PKGS[@]}"; do
    if is_pkg_present_in_dpkg "$pkg"; then
      has_ubuntu_docker="true"
      break
    fi
  done

  if is_pkg_present_in_dpkg "docker-ce" || is_pkg_present_in_dpkg "docker-ce-cli" || is_pkg_present_in_dpkg "containerd.io"; then
    has_docker_ce="true"
  fi

  if [[ "$has_ubuntu_docker" == "true" ]]; then
    UPGRADE_MODE="migrate"
  elif [[ "$has_docker_ce" == "true" ]]; then
    UPGRADE_MODE="upgrade"
  else
    UPGRADE_MODE="fresh"
  fi
}

print_plan_summary() {
  printf '\n%b============================================================%b\n' "$BOLD" "$NC"
  printf '%b Air-Gapped Docker CE Execution Plan%b\n' "$BOLD" "$NC"
  printf '%b============================================================%b\n' "$BOLD" "$NC"
  printf 'Host OS        : %s (codename: %s, arch: %s)\n' "$HOST_OS_PRETTY" "$HOST_CODENAME" "$HOST_ARCH"
  printf 'Package Source : %s\n' "$DEB_DIR"
  case "$UPGRADE_MODE" in
    fresh)   printf 'Mode           : Fresh Install (no existing Docker detected)\n' ;;
    migrate) printf 'Mode           : Migrate Ubuntu distro Docker -> Docker CE\n' ;;
    upgrade) printf 'Mode           : In-Place Docker CE Update / Upgrade\n' ;;
  esac

  if [[ "$UPGRADE_MODE" == "migrate" ]]; then
    printf '\nPackages to remove WITHOUT --purge (preserves /var/lib/docker):\n'
    local pkg
    for pkg in "${LEGACY_UBUNTU_PKGS[@]}"; do
      if is_pkg_present_in_dpkg "$pkg"; then
        printf '  - %-28s %s\n' "$pkg" "$(get_pkg_version "$pkg")"
      fi
    done
  fi

  printf '\nPackages to install:\n'
  local pkg cur tgt note
  for pkg in "${SELECTED_PKGS[@]}"; do
    cur="$(get_pkg_version "$pkg")"
    tgt="${DEB_VER_BY_PKG[$pkg]}"
    note=""
    if [[ -n "$cur" ]]; then
      if dpkg --compare-versions "$tgt" eq "$cur"; then
        note=" (same version - reinstall)"
      elif dpkg --compare-versions "$tgt" lt "$cur"; then
        note=" (DOWNGRADE from ${cur}!)"
      else
        note=" (upgrade from ${cur})"
      fi
    fi
    printf '  + %-28s %s%s\n' "$pkg" "$tgt" "$note"
  done

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    local -a running_list=()
    mapfile -t running_list < <(docker ps --format '{{.Names}}' 2>/dev/null || true)
    printf '\nRunning containers (%d):\n' "${#running_list[@]}"
    if [[ "${#running_list[@]}" -gt 0 ]]; then
      printf '  %s\n' "${running_list[*]}"
      printf '  (Will stop gracefully with %ss timeout, then restart after upgrade.)\n' "$STOP_TIMEOUT"
    else
      printf '  none\n'
    fi
  fi
  printf '%b============================================================%b\n\n' "$BOLD" "$NC"
}

run_execution() {
  local timestamp
  timestamp="$(date +%Y%m%d-%H%M%S)"
  BACKUP_DIR="${SCRIPT_DIR}/docker-upgrade-backup-${timestamp}"
  LOG_FILE="${SCRIPT_DIR}/docker-upgrade-${timestamp}.log"

  local SUDO=""
  if [[ "$(id -u)" -ne 0 ]]; then
    SUDO="sudo"
    log_info "Authenticating sudo credentials..."
    sudo -v || die "sudo authentication failed."
  fi

  # Check dpkg database is clean before starting
  local audit_out
  audit_out="$($SUDO dpkg --audit || true)"
  if [[ -n "$audit_out" ]]; then
    printf '%s\n' "$audit_out" >&2
    die "dpkg database is not clean. Fix existing dpkg issues before continuing."
  fi

  mkdir -p "$BACKUP_DIR"
  exec > >(tee -a "$LOG_FILE") 2>&1
  log_info "Logging execution to ${LOG_FILE}"
  log_info "Saving backups to ${BACKUP_DIR}"

  # Snapshot current state
  dpkg -l > "${BACKUP_DIR}/dpkg-before.txt"
  if [[ -d /etc/docker ]]; then
    $SUDO cp -a /etc/docker "${BACKUP_DIR}/etc-docker"
  fi
  if [[ -d /etc/containerd ]]; then
    $SUDO cp -a /etc/containerd "${BACKUP_DIR}/etc-containerd"
  fi

  local -a RUNNING_CONTAINERS=()
  local had_var_lib_docker="false"
  local had_var_lib_containerd="false"
  [[ -d /var/lib/docker ]] && had_var_lib_docker="true"
  [[ -d /var/lib/containerd ]] && had_var_lib_containerd="true"

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker version > "${BACKUP_DIR}/docker-version-before.txt" 2>&1 || true
    docker info > "${BACKUP_DIR}/docker-info-before.txt" 2>&1 || true
    docker ps -a --no-trunc > "${BACKUP_DIR}/docker-ps-a-before.txt" 2>&1 || true
    mapfile -t RUNNING_CONTAINERS < <(docker ps --format '{{.Names}}' 2>/dev/null || true)
    if [[ "${#RUNNING_CONTAINERS[@]}" -gt 0 ]]; then
      printf '%s\n' "${RUNNING_CONTAINERS[@]}" > "${BACKUP_DIR}/running-containers.txt"
      log_info "Gracefully stopping ${#RUNNING_CONTAINERS[@]} running container(s) (timeout ${STOP_TIMEOUT}s)..."
      local -a priority_stop=() last_stop=()
      local c
      for c in "${RUNNING_CONTAINERS[@]}"; do
        case "${c,,}" in
          *timescaledb*|*postgres*|*mysql*|*mariadb*|*mongo*|*redis*)
            last_stop+=("$c")
            ;;
          *)
            priority_stop+=("$c")
            ;;
        esac
      done
      if [[ "${#priority_stop[@]}" -gt 0 ]]; then
        docker stop -t "$STOP_TIMEOUT" "${priority_stop[@]}"
      fi
      if [[ "${#last_stop[@]}" -gt 0 ]]; then
        docker stop -t "$STOP_TIMEOUT" "${last_stop[@]}"
      fi
      log_ok "Running containers stopped cleanly."
    else
      : > "${BACKUP_DIR}/running-containers.txt"
    fi
  fi

  if [[ -n "$SUDO" ]]; then
    sudo -v
  fi

  # Stop existing services if present
  if [[ "$UPGRADE_MODE" != "fresh" ]]; then
    log_info "Stopping docker and containerd services..."
    $SUDO systemctl stop docker.socket docker.service containerd.service 2>/dev/null || true
  fi

  # Remove conflicting Ubuntu distro packages (NEVER --purge)
  if [[ "$UPGRADE_MODE" == "migrate" ]]; then
    local -a to_remove=()
    local pkg
    for pkg in "${LEGACY_UBUNTU_PKGS[@]}"; do
      if is_pkg_present_in_dpkg "$pkg"; then
        to_remove+=("$pkg")
      fi
    done
    if [[ "${#to_remove[@]}" -gt 0 ]]; then
      log_info "Removing Ubuntu Docker packages (preserving /var/lib/docker): ${to_remove[*]}"
      $SUDO dpkg --remove "${to_remove[@]}"
    fi
  fi

  if [[ "$had_var_lib_docker" == "true" ]]; then
    [[ -d /var/lib/docker ]] || die "/var/lib/docker unexpectedly missing after package removal!"
  fi
  if [[ "$had_var_lib_containerd" == "true" ]]; then
    [[ -d /var/lib/containerd ]] || die "/var/lib/containerd unexpectedly missing after package removal!"
  fi

  log_info "Installing Docker CE packages..."
  $SUDO dpkg -i "${SELECTED_DEBS[@]}"

  $SUDO systemctl daemon-reload
  $SUDO systemctl enable containerd.service docker.service docker.socket >/dev/null 2>&1 || true
  $SUDO systemctl restart containerd.service
  $SUDO systemctl restart docker.socket docker.service

  log_info "Waiting for Docker daemon readiness..."
  local ready=0
  for _ in $(seq 1 30); do
    if $SUDO docker info >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  [[ "$ready" -eq 1 ]] || die "Docker daemon did not become ready within 30s. Check: sudo journalctl -u docker -u containerd -n 50"

  # Fresh install: offer adding non-root user to docker group
  if [[ "$UPGRADE_MODE" == "fresh" ]]; then
    local target_user="${SUDO_USER:-$USER}"
    if [[ -n "$target_user" && "$target_user" != "root" ]]; then
      if ! id -nG "$target_user" | grep -qw docker; then
        if prompt_yes_no "Add user '${target_user}' to the 'docker' group (run docker without sudo)?" "y"; then
          $SUDO usermod -aG docker "$target_user"
          log_ok "Added '${target_user}' to 'docker' group (re-login or run 'newgrp docker' to apply)."
        fi
      fi
    fi
  fi

  # Restart previously running containers
  if [[ "${#RUNNING_CONTAINERS[@]}" -gt 0 ]]; then
    log_info "Starting previously running containers..."
    local -a db_or_mgr=() rest_containers=()
    local c
    for c in "${RUNNING_CONTAINERS[@]}"; do
      case "${c,,}" in
        *timescaledb*|*postgres*|*mysql*|*mariadb*|*mongo*|*redis*|arcane)
          db_or_mgr+=("$c")
          ;;
        *)
          rest_containers+=("$c")
          ;;
      esac
    done

    if [[ "${#db_or_mgr[@]}" -gt 0 ]]; then
      $SUDO docker start "${db_or_mgr[@]}"
      sleep 5
    fi
    if [[ "${#rest_containers[@]}" -gt 0 ]]; then
      $SUDO docker start "${rest_containers[@]}"
    fi
    sleep 3
  fi

  printf '\n'
  log_ok "=== POST-INSTALL / UPGRADE VERIFICATION ==="
  $SUDO docker --version
  $SUDO docker compose version
  $SUDO docker buildx version
  printf '\n--- Systemd unit states ---\n'
  systemctl is-active containerd.service docker.socket docker.service
  printf '\n--- Installed Docker packages ---\n'
  dpkg -l | grep -iE 'docker|containerd|runc' || true

  if [[ "${#RUNNING_CONTAINERS[@]}" -gt 0 ]]; then
    printf '\n--- Container status ---\n'
    $SUDO docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"
    local -a failed=()
    local c state
    for c in "${RUNNING_CONTAINERS[@]}"; do
      state="$($SUDO docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo "false")"
      if [[ "$state" != "true" ]]; then
        failed+=("$c")
      fi
    done
    if [[ "${#failed[@]}" -gt 0 ]]; then
      die "Docker upgraded, but container(s) failed to restart: ${failed[*]}"
    fi
  fi

  if [[ "$UPGRADE_MODE" == "migrate" ]] || dpkg-query -W -f='${Status}' docker.io 2>/dev/null | grep -q "config-files"; then
    printf '\n'
    log_warn "IMPORTANT: Do NOT run 'dpkg --purge docker.io' or 'apt purge docker.io' on the residual 'rc' docker.io entry; Ubuntu's docker.io postrm purge hook deletes /var/lib/docker."
  fi

  printf '\n'
  log_ok "Completed cleanly! Backup: ${BACKUP_DIR} | Log: ${LOG_FILE}"
}

main() {
  parse_args "$@"
  check_host_environment
  resolve_deb_dir
  discover_debs
  select_packages
  validate_dependencies_and_collisions
  detect_mode
  print_plan_summary

  if [[ "$DRY_RUN" == "true" ]]; then
    log_ok "Dry-run complete. No changes were made to the system."
    exit 0
  fi

  if ! prompt_yes_no "Proceed with this Docker CE action?" "n"; then
    log_info "Aborted by user. No changes were made."
    exit 0
  fi

  run_execution
}

main "$@"
