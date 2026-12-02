#!/usr/bin/env bash
# Personal Proxmox VE helper: creates a Debian LXC that runs Frigate's official
# Docker image with Intel GPU object detection and video decoding.
# Standalone implementation following the Community Scripts interaction style.
set -Eeuo pipefail
export LC_ALL=C.UTF-8

readonly HELPER_VERSION="1.3.0"
readonly FRIGATE_IMAGE_DEFAULT="ghcr.io/blakeblackshear/frigate:stable"
readonly DEFAULT_ROOTFS_GB=32
readonly MIN_ROOTFS_GB=24
readonly DEFAULT_MEDIA_GB=256
readonly MIN_MEDIA_GB=16
readonly MIN_ROOT_STORAGE_FREE_GB=4
readonly MIN_TEMPLATE_STORAGE_FREE_GB=1
readonly BACKTITLE="Frigate Proxmox Helper"

ACTION="install"
TARGET_CT=""
CTID=""
CT_TOUCHED=0
SNAPSHOT_NAME=""
GPU_NODE=""
NPU_NODE=""
API_BIND="127.0.0.1"
CHECK_PROBLEMS=0

# Colors and icons in the Community Scripts style. Icon names carry an ICON_
# prefix so they never clash with settings such as GATEWAY or BRIDGE.
readonly YW=$'\033[33m' YWB=$'\033[93m' BL=$'\033[36m' RD=$'\033[01;31m'
readonly GN=$'\033[1;92m' DGN=$'\033[32m' BGN=$'\033[4;92m' BOLD=$'\033[1m' CL=$'\033[m'
readonly BFR=$'\r\033[K' TAB="  "
readonly ICON_OK="${TAB}✔️${TAB}" ICON_ERR="${TAB}✖️${TAB}" ICON_WARN="${TAB}💡${TAB}" ICON_NOTE="${TAB}🔹${TAB}"
readonly ICON_WAIT="${TAB}⏳${TAB}" ICON_ID="${TAB}🆔${TAB}" ICON_OS="${TAB}🖥️${TAB}" ICON_TYPE="${TAB}📦${TAB}"
readonly ICON_DISK="${TAB}💾${TAB}" ICON_CPU="${TAB}🧠${TAB}" ICON_RAM="${TAB}🛠️${TAB}" ICON_HOST="${TAB}🏠${TAB}"
readonly ICON_BRIDGE="${TAB}🌉${TAB}" ICON_NET="${TAB}📡${TAB}" ICON_GW="${TAB}🌐${TAB}" ICON_VLAN="${TAB}🏷️${TAB}"
readonly ICON_GPU="${TAB}🎮${TAB}" ICON_MODEL="${TAB}🤖${TAB}" ICON_ARGS="${TAB}🧩${TAB}"
readonly ICON_GO="${TAB}🚀${TAB}" ICON_INFO="${TAB}💡${TAB}" ICON_KEY="${TAB}🔑${TAB}" ICON_SETTINGS="${TAB}⚙️${TAB}"

# Like the Community Scripts $STD: command output goes to a log file and a
# spinner shows progress. VERBOSE=yes prints everything instead.
VERBOSE="${VERBOSE:-no}"
LOG_FILE="/tmp/frigate-helper-$(date +%Y%m%d-%H%M%S).log"
SPINNER_PID=""

header_info() {
  [[ -t 1 ]] && clear
  printf '%s' "$BL"
  cat <<'BANNER'
    ______     _             __
   / ____/____(_)___ _____ _/ /____
  / /_  / ___/ / __ `/ __ `/ __/ _ \
 / __/ / /  / / /_/ / /_/ / /_/  __/
/_/   /_/  /_/\__, /\__,_/\__/\___/
             /____/
BANNER
  printf '%s\n%sFrigate NVR LXC · Personal Proxmox VE Helper v%s · Debian 13 · Official Docker image · Intel GPU%s\n\n' \
    "$CL" "$DGN" "$HELPER_VERSION" "$CL"
}

spinner_stop() {
  if [[ -n "$SPINNER_PID" ]]; then
    kill "$SPINNER_PID" 2>/dev/null || true
    wait "$SPINNER_PID" 2>/dev/null || true
    SPINNER_PID=""
    printf '%s' "$BFR" >&2
  fi
}

# Starts a step. msg_ok or msg_error replaces the line when the step ends.
msg_info() {
  local text="$*"
  spinner_stop
  if [[ -t 2 && "$VERBOSE" != yes ]] && (( BASH_SUBSHELL == 0 )); then
    (
      trap - ERR
      frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
      i=0
      while :; do
        printf '%s %s %s%s%s' "$BFR" "${frames:i++%10:1}" "$YW" "$text" "$CL" >&2
        sleep 0.1
      done
    ) &
    SPINNER_PID=$!
  else
    printf '%s%s%s%s\n' "$ICON_WAIT" "$YW" "$text" "$CL" >&2
  fi
}
msg_ok() { spinner_stop; printf '%s%s%s%s%s\n' "$BFR" "$ICON_OK" "$GN" "$*" "$CL"; }
msg_note() { spinner_stop; printf '%s%s\n' "$ICON_NOTE" "$*"; }
msg_warn() { spinner_stop; printf '%s%s%s%s\n' "$ICON_WARN" "$YWB" "$*" "$CL" >&2; }
msg_error() { spinner_stop; printf '%s%s%s%s%s\n' "$BFR" "$ICON_ERR" "$RD" "$*" "$CL" >&2; }
die() { msg_error "$*"; print_ct_context; exit 1; }

# Prints one "icon  Label: value" settings line.
setting_line() { printf '%s%s%s: %s%s%s\n' "$1" "$BOLD$DGN" "$2" "$BGN" "$3" "$CL"; }

# Runs a command with its output in $LOG_FILE (unless VERBOSE=yes). On
# failure the end of the log is shown, so errors are never hidden.
run_quiet() {
  local rc=0
  if [[ "$VERBOSE" == yes ]]; then
    spinner_stop
    "$@"
    return
  fi
  "$@" >>"$LOG_FILE" 2>&1 || rc=$?
  if (( rc != 0 )); then
    msg_error "'$1 ${2:-}' failed (exit ${rc}). Last lines of ${LOG_FILE}:"
    tail -n 25 "$LOG_FILE" >&2
  fi
  return "$rc"
}

# whiptail draws over the terminal, so any running spinner stops first.
whiptail() { spinner_stop; command whiptail "$@"; }

exit_script() {
  spinner_stop
  printf '%s%sUser exited script%s\n' "$ICON_ERR" "$RD" "$CL"
  exit 0
}
die() { msg_error "$*"; print_ct_context; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: $0                  Create a new Frigate LXC (interactive)
       $0 --repair CTID    Reinstall Docker and the helper scripts in an existing helper LXC; keeps config and recordings
       $0 --update CTID    Snapshot the LXC, then run its in-container update and GPU health check
       $0 --check CTID     Read-only report of the LXC's Frigate/GPU state (changes nothing)

Command output goes to a log in /tmp. Run with VERBOSE=yes to see it live.
EOF
  exit 2
}

print_ct_context() {
  if [[ "$CT_TOUCHED" == 1 ]] && (( BASH_SUBSHELL == 0 )); then
    msg_error "Container ${CTID} was left in place for troubleshooting; it was not deleted."
    if [[ "$ACTION" == install ]]; then
      msg_error "Fix the cause, then run: bash $0 --repair ${CTID}   (do not rerun the installer; it would create another container)"
    fi
    if [[ -n "$SNAPSHOT_NAME" ]]; then
      msg_error "To return to the state before this run: pct rollback ${CTID} ${SNAPSHOT_NAME}"
    fi
  fi
  return 0
}

on_error() {
  local status="$1" line="$2"
  trap - ERR
  msg_error "Stopped at line ${line} (exit ${status})."
  [[ -s "$LOG_FILE" ]] && msg_error "Full output of this run: ${LOG_FILE}"
  print_ct_context
  exit "$status"
}
trap 'on_error "$?" "$LINENO"' ERR
trap 'spinner_stop' EXIT

# ---------------------------------------------------------------------------
# Host checks
# ---------------------------------------------------------------------------

check_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run this on the Proxmox VE host as root."
}

arch_check() {
  [[ "$(dpkg --print-architecture 2>/dev/null || true)" == amd64 ]] || die "This installer requires an amd64 Proxmox host with Intel graphics."
}

pve_check() {
  local version major_minor major minor
  command -v pveversion >/dev/null 2>&1 || die "This does not look like a Proxmox VE host (pveversion not found)."
  version="$(pveversion | awk -F/ 'NR == 1 { print $2 }' | cut -d- -f1)"
  major_minor="$(cut -d. -f1-2 <<<"$version")"
  [[ "$major_minor" =~ ^([0-9]+)\.([0-9]+)$ ]] || die "Could not parse Proxmox VE version '${version:-unknown}'."
  major=$((10#${BASH_REMATCH[1]}))
  minor=$((10#${BASH_REMATCH[2]}))
  (( (major == 8 && minor >= 4) || major == 9 )) || die "Unsupported Proxmox VE version '${version:-unknown}'. This helper requires PVE 8.4 or newer in the 8.x/9.x series."
}

host_gpu_check() {
  local pci_dir vendor device class driver kernel
  local found=0
  kernel="$(uname -r | cut -d- -f1)"
  for pci_dir in /sys/bus/pci/devices/*; do
    [[ -r "$pci_dir/vendor" && -r "$pci_dir/device" && -r "$pci_dir/class" ]] || continue
    vendor="$(<"$pci_dir/vendor")"
    class="$(<"$pci_dir/class")"
    [[ "$vendor" == 0x8086 && "$class" == 0x03* ]] || continue
    device="$(<"$pci_dir/device")"
    driver=""
    if [[ -L "$pci_dir/driver" ]]; then driver="$(basename "$(readlink -f "$pci_dir/driver")")"; fi
    found=1
    msg_ok "Intel GPU ${vendor#0x}:${device#0x} (host driver: ${driver:-unbound}, kernel ${kernel})"
  done
  (( found == 1 )) || die "No Intel PCI display device was found. This helper requires an Intel GPU on the Proxmox host."
}

is_intel_render_node() {
  local node="$1" vendor_file
  [[ "$node" =~ ^/dev/dri/renderD[0-9]+$ && -c "$node" ]] || return 1
  vendor_file="/sys/class/drm/$(basename "$node")/device/vendor"
  [[ -r "$vendor_file" && "$(<"$vendor_file")" == 0x8086 ]]
}

find_intel_render_node() {
  local sys_node node
  for sys_node in /sys/class/drm/renderD*; do
    [[ -e "$sys_node" ]] || continue
    node="/dev/dri/$(basename "$sys_node")"
    if is_intel_render_node "$node"; then
      printf '%s' "$node"
      return 0
    fi
  done
  return 1
}

ssh_check() {
  if [[ -n "${SSH_CLIENT:-}" ]]; then
    if ! whiptail --backtitle "$BACKTITLE" --defaultno --title "SSH SESSION DETECTED" \
      --yesno "It is safer to run this from the Proxmox web shell. Continue over SSH?" 10 68; then
      die "Cancelled from SSH session."
    fi
  fi
}

# ---------------------------------------------------------------------------
# Container helpers
# ---------------------------------------------------------------------------

available_id() {
  local candidate
  candidate="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]')"
  [[ "$candidate" =~ ^[0-9]+$ ]] || die "Could not get the next free guest ID from Proxmox."
  while [[ -e "/etc/pve/lxc/${candidate}.conf" || -e "/etc/pve/qemu-server/${candidate}.conf" ]]; do
    candidate=$((candidate + 1))
  done
  printf '%s' "$candidate"
}

validate_ctid_format() {
  [[ "$1" =~ ^[1-9][0-9]{2,8}$ ]] || die "CTID must be a number of at least 100, with no leading zero."
}

validate_new_id() {
  local candidate="$1"
  validate_ctid_format "$candidate"
  [[ ! -e "/etc/pve/lxc/${candidate}.conf" && ! -e "/etc/pve/qemu-server/${candidate}.conf" ]] || die "Guest ID ${candidate} is already in use. Nothing was changed."
}

ct_running() {
  pct status "$1" 2>/dev/null | grep -q 'status: running'
}

wait_for_ct() {
  local ct="$1"
  for _ in $(seq 1 30); do
    if pct exec "$ct" -- true >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

ct_config_value() {
  pct config "$1" | awk -F': ' -v key="$2" '$1 == key { print $2; exit }'
}

ct_mapped_render_node() {
  pct config "$1" | awk -F': ' '
    $1 ~ /^dev[0-9]+$/ {
      n = split($2, parts, ",")
      for (i = 1; i <= n; i++) {
        item = parts[i]
        sub(/^path=/, "", item)
        if (item ~ /^\/dev\/dri\/renderD[0-9]+$/) { print item; exit }
      }
    }'
}

# Prints the devN key already mapping a path that matches $2, or the first free
# devN that is not $3 (so the GPU and NPU never get the same slot).
dev_slot_for() {
  local ct="$1" pattern="$2" exclude="${3:-}" config key index
  config="$(pct config "$ct")"
  key="$(awk -F': ' -v re="$pattern" '$1 ~ /^dev[0-9]+$/ && $2 ~ re { print $1; exit }' <<<"$config")"
  if [[ -z "$key" ]]; then
    for index in $(seq 0 255); do
      [[ "dev${index}" == "$exclude" ]] && continue
      if ! grep -q "^dev${index}: " <<<"$config"; then key="dev${index}"; break; fi
    done
  fi
  [[ -n "$key" ]] || die "No free devN slot on CT ${ct}."
  printf '%s' "$key"
}

render_dev_slot() {
  dev_slot_for "$1" '/dev/dri/renderD[0-9]+'
}

npu_dev_slot() {
  dev_slot_for "$1" '/dev/accel/accel[0-9]+' "$(render_dev_slot "$1")"
}

is_intel_npu_node() {
  local node="$1" vendor_file
  [[ "$node" =~ ^/dev/accel/accel[0-9]+$ && -c "$node" ]] || return 1
  vendor_file="/sys/class/accel/$(basename "$node")/device/vendor"
  [[ -r "$vendor_file" && "$(<"$vendor_file")" == 0x8086 ]]
}

find_intel_npu_node() {
  local sys_node node
  for sys_node in /sys/class/accel/accel*; do
    [[ -e "$sys_node" ]] || continue
    node="/dev/accel/$(basename "$sys_node")"
    if is_intel_npu_node "$node"; then
      printf '%s' "$node"
      return 0
    fi
  done
  return 1
}

ct_mapped_npu_node() {
  pct config "$1" | awk -F': ' '
    $1 ~ /^dev[0-9]+$/ {
      n = split($2, parts, ",")
      for (i = 1; i <= n; i++) {
        item = parts[i]
        sub(/^path=/, "", item)
        if (item ~ /^\/dev\/accel\/accel[0-9]+$/) { print item; exit }
      }
    }'
}

features_need_change() {
  local existing
  existing="$(ct_config_value "$1" features)"
  [[ ",${existing}," == *",nesting=1,"* && ",${existing}," == *",keyctl=1,"* ]] && return 1
  return 0
}

ensure_lxc_features() {
  local target_ct="$1" existing feature
  local -a features=()
  existing="$(ct_config_value "$target_ct" features)"
  if [[ -n "$existing" ]]; then
    local -a current_features=()
    IFS=',' read -r -a current_features <<<"$existing"
    for feature in "${current_features[@]}"; do
      case "$feature" in nesting=*|keyctl=*) continue ;; esac
      features+=("$feature")
    done
  fi
  features+=(nesting=1 keyctl=1)
  local IFS=,
  pct set "$target_ct" --features "${features[*]}"
}

take_snapshot() {
  local ct="$1" reason="$2" name
  name="frigate-${reason}-$(date +%Y%m%d-%H%M%S)"
  msg_info "Creating snapshot ${name} of CT ${ct}"
  if run_quiet pct snapshot "$ct" "$name" --description "Before Frigate helper ${reason} (helper v${HELPER_VERSION})"; then
    SNAPSHOT_NAME="$name"
    msg_ok "Created snapshot ${name}"
    return 0
  fi
  if whiptail --backtitle "$BACKTITLE" --defaultno --title "SNAPSHOT FAILED" \
    --yesno "Could not snapshot CT ${ct} (its storage may not support snapshots).\n\nContinue WITHOUT a rollback point? Choose No and back it up with vzdump first if unsure." 12 74; then
    msg_warn "Continuing without a snapshot."
    return 0
  fi
  die "Cancelled because no snapshot could be created. Nothing was changed."
}

validate_existing_ct() {
  local candidate="$1" purpose="$2" os_info
  validate_ctid_format "$candidate"
  [[ -f "/etc/pve/lxc/${candidate}.conf" ]] || die "LXC ${candidate} does not exist on this node."
  EXISTING_HOSTNAME="$(ct_config_value "$candidate" hostname)"
  [[ -n "$EXISTING_HOSTNAME" ]] || die "Could not read the hostname for LXC ${candidate}."
  GPU_NODE="$(ct_mapped_render_node "$candidate")"
  [[ -n "$GPU_NODE" ]] || die "LXC ${candidate} has no /dev/dri/renderD* mapping; refusing to modify it."
  is_intel_render_node "$GPU_NODE" || die "LXC ${candidate} maps ${GPU_NODE}, which is not an Intel render node on this host."
  NPU_NODE="$(ct_mapped_npu_node "$candidate")"
  if [[ -n "$NPU_NODE" ]]; then
    is_intel_npu_node "$NPU_NODE" || die "LXC ${candidate} maps ${NPU_NODE}, which is not an Intel NPU on this host."
  fi
  ct_running "$candidate" || die "LXC ${candidate} must be running before ${purpose}."
  os_info="$(pct exec "$candidate" -- bash -c '. /etc/os-release; printf "%s:%s" "$ID" "$VERSION_ID"' 2>/dev/null || true)"
  [[ "$os_info" == debian:13 ]] || die "Only Debian 13 containers are supported; CT ${candidate} reports '${os_info:-unknown}'."
  pct exec "$candidate" -- test -f /etc/frigate-helper/proxmox-helper-managed 2>/dev/null \
    || die "CT ${candidate} has no Frigate helper ownership marker. Refusing to modify a container this helper did not create."
}

ct_marker_version() {
  pct exec "$1" -- sed -n 's/^HELPER_VERSION=//p' /etc/frigate-helper/proxmox-helper-managed 2>/dev/null | head -n1 || true
}

# ---------------------------------------------------------------------------
# Interactive setup
# ---------------------------------------------------------------------------

active_storages() {
  local content="$1"
  pvesm status --content "$content" 2>/dev/null | awk 'NR > 1 && $3 == "active" { print $1 }'
}

storage_free_kib() {
  local storage="$1" content="$2"
  pvesm status --content "$content" 2>/dev/null | awk -v wanted="$storage" 'NR > 1 && $1 == wanted && $3 == "active" { print $6; found=1; exit } END { if (!found) exit 1 }'
}

ask_default() {
  local prompt="$1" default="$2" answer
  answer="$(whiptail --backtitle "$BACKTITLE" --title "ADVANCED SETTINGS" \
    --inputbox "$prompt" 10 72 "$default" 3>&1 1>&2 2>&3)" || die "Advanced setup cancelled."
  printf '%s' "$answer"
}

start_script() {
  local choice
  choice="$(whiptail --backtitle "$BACKTITLE" --title "FRIGATE LXC OPTIONS" \
    --ok-button "Select" --cancel-button "Exit Script" \
    --menu "\nChoose how to create the Frigate container:" 14 80 2 \
    "1" "Default Install   (6 cores, 8 GiB RAM, 32+${DEFAULT_MEDIA_GB} GiB disks, DHCP)" \
    "2" "Advanced Install  (resources, disks, static IP/VLAN, HA port, detector)" \
    3>&1 1>&2 2>&3)" || exit_script
  case "$choice" in
    1) MODE="default" ;;
    2) MODE="advanced" ;;
    *) exit_script ;;
  esac
  printf '%s%sUsing %s Settings%s\n' "$ICON_SETTINGS" "$BOLD$BL" "${MODE^}" "$CL"
}

# Lists the chosen settings the way Community Scripts does before creation.
echo_settings() {
  setting_line "$ICON_ID" "Container ID" "$NEW_CTID"
  setting_line "$ICON_OS" "Operating System" "Debian 13"
  setting_line "$ICON_TYPE" "Container Type" "Unprivileged"
  setting_line "$ICON_DISK" "Disk Size" "${ROOTFS_GB} GiB root + ${MEDIA_GB} GiB recordings on ${ROOT_STORAGE}"
  setting_line "$ICON_CPU" "CPU Cores" "$CORES"
  setting_line "$ICON_RAM" "RAM Size" "${MEMORY} MiB (+${SWAP} MiB swap)"
  setting_line "$ICON_HOST" "Hostname" "$CT_HOSTNAME"
  setting_line "$ICON_BRIDGE" "Bridge" "$BRIDGE"
  setting_line "$ICON_NET" "IPv4" "$NET_IP"
  [[ -z "$GATEWAY" ]] || setting_line "$ICON_GW" "Gateway" "$GATEWAY"
  [[ -z "$VLAN" ]] || setting_line "$ICON_VLAN" "VLAN Tag" "$VLAN"
  setting_line "$ICON_GPU" "GPU" "${GPU_NODE} (video decoding)"
  setting_line "$ICON_MODEL" "Object Detection" "Intel ${DETECT_DEVICE}${NPU_NODE:+ (${NPU_NODE})}"
  setting_line "$ICON_ARGS" "Port 5000 (no login)" "$([[ "$API_BIND" == 0.0.0.0 ]] && printf 'exposed on LAN' || printf 'container-only')"
}

choose_storage() {
  local label="$1" content="$2" preferred="$3" minimum_free_gib="$4"
  local choices selected item free_kib free_gib minimum_free_kib
  local -a menu=()
  local -a usable=()
  choices="$(active_storages "$content")"
  [[ -n "$choices" ]] || die "No active Proxmox storage supports content type '$content'."
  minimum_free_kib=$((minimum_free_gib * 1024 * 1024))
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    free_kib="$(storage_free_kib "$item" "$content" || true)"
    [[ "$free_kib" =~ ^[0-9]+$ ]] || continue
    (( free_kib >= minimum_free_kib )) || continue
    free_gib=$((free_kib / 1024 / 1024))
    usable+=("$item")
    menu+=("$item" "Free: ${free_gib} GiB")
  done <<<"$choices"
  (( ${#usable[@]} > 0 )) || die "No active '$content' storage has at least ${minimum_free_gib} GiB free. Check pvesm status before retrying."
  if printf '%s\n' "${usable[@]}" | grep -Fxq "$preferred"; then
    selected="$preferred"
  else
    selected="${usable[0]}"
  fi
  if [[ "$MODE" == advanced ]]; then
    selected="$(whiptail --backtitle "$BACKTITLE" --title "STORAGE" \
      --menu "$label storage" 16 72 8 "${menu[@]}" 3>&1 1>&2 2>&3)" || die "Storage selection cancelled."
  fi
  printf '%s\n' "${usable[@]}" | grep -Fxq "$selected" || die "Storage '$selected' does not meet the active/free-space requirements for '$content'."
  free_kib="$(storage_free_kib "$selected" "$content")" || die "Could not read free space for storage '$selected'."
  free_gib=$((free_kib / 1024 / 1024))
  msg_ok "$label storage: $selected (${free_gib} GiB free)" >&2
  printf '%s' "$selected"
}

valid_ipv4() {
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

# ---------------------------------------------------------------------------
# Frigate installation (fresh install and repair)
# ---------------------------------------------------------------------------

install_frigate() {
  local target_ct="$1"
  local render_gid root_free_kib slot desired current npu_slot npu_desired needs_restart=0
  root_free_kib="$(pct exec "$target_ct" -- df -Pk / | awk 'NR == 2 { print $4 }')"
  [[ "$root_free_kib" =~ ^[0-9]+$ ]] || die "Could not determine free root-disk space inside CT ${target_ct}."
  (( root_free_kib >= 10 * 1024 * 1024 )) || die "CT ${target_ct} needs at least 10 GiB free on / for Docker and the Frigate image; it has $((root_free_kib / 1024 / 1024)) GiB."
  msg_info "Installing Docker and the Frigate helper scripts"
  run_quiet pct exec "$target_ct" -- env \
    HELPER_VERSION="$HELPER_VERSION" \
    CTID="$target_ct" \
    GPU_NODE="$GPU_NODE" \
    NPU_NODE="$NPU_NODE" \
    API_BIND="$API_BIND" \
    FRIGATE_IMAGE_DEFAULT="$FRIGATE_IMAGE_DEFAULT" \
    bash -s <<'IN_CONTAINER'
set -Eeuo pipefail
trap 'echo "In-container setup failed at line $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/var/backups/frigate-helper/$STAMP"

if [[ -e /usr/bin/update || -L /usr/bin/update ]] && ! grep -Fq 'exec /usr/local/bin/frigate-helper update' /usr/bin/update; then
  echo "/usr/bin/update already exists and is not managed by this helper; refusing to overwrite it." >&2
  exit 1
fi

for _ in $(seq 1 60); do
  getent hosts deb.debian.org >/dev/null 2>&1 && break
  sleep 2
done
getent hosts deb.debian.org >/dev/null 2>&1 || { echo "No working DNS/network inside the container after 120 seconds." >&2; exit 1; }

for managed in /etc/systemd/system/frigate.service /etc/frigate-helper/frigate.env /etc/frigate-helper/proxmox-helper-managed \
  /usr/local/bin/frigate-helper /usr/local/sbin/frigate-run /usr/local/sbin/frigate-healthcheck /usr/local/sbin/frigate-validate-config \
  /usr/bin/update /etc/profile.d/00-frigate-details.sh /etc/systemd/system/container-getty@1.service.d/override.conf \
  /usr/local/lib/frigate-helper/immich-faces-to-frigate.py; do
  if [[ -e "$managed" ]]; then
    mkdir -p "$BACKUP_DIR"
    cp -a --parents -- "$managed" "$BACKUP_DIR/"
  fi
done
[[ -d "$BACKUP_DIR" ]] && echo "Backed up existing helper files to $BACKUP_DIR"

apt-get update
apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade -y
apt-get install -y --no-install-recommends ca-certificates curl docker.io docker-cli python3 python3-yaml
systemctl enable --now docker.service

mkdir -p /etc/frigate-helper /opt/frigate/config /media/frigate
getent group render >/dev/null || groupadd --system render
RENDER_GID="$(getent group render | cut -d: -f3)"
printf '%s\n' "$RENDER_GID" >/etc/frigate-helper/render.gid

FRIGATE_IMAGE="$FRIGATE_IMAGE_DEFAULT"
FRIGATE_SHM_SIZE="512m"
FRIGATE_TMPFS_BYTES="1000000000"
FRIGATE_EXTRA_DOCKER_ARGS=""
if [[ -r /etc/frigate-helper/frigate.env ]]; then
  # shellcheck disable=SC1091
  . /etc/frigate-helper/frigate.env
  API_BIND="${FRIGATE_API_BIND:-$API_BIND}"
fi
[[ "$API_BIND" == 0.0.0.0 ]] || API_BIND="127.0.0.1"

cat >/etc/frigate-helper/frigate.env <<EOF
FRIGATE_IMAGE="${FRIGATE_IMAGE}"
FRIGATE_GPU_NODE="${GPU_NODE}"
FRIGATE_NPU_NODE="${NPU_NODE}"
FRIGATE_RENDER_GID="${RENDER_GID}"
FRIGATE_API_BIND="${API_BIND}"
FRIGATE_SHM_SIZE="${FRIGATE_SHM_SIZE}"
FRIGATE_TMPFS_BYTES="${FRIGATE_TMPFS_BYTES}"
FRIGATE_EXTRA_DOCKER_ARGS="${FRIGATE_EXTRA_DOCKER_ARGS}"
EOF
chmod 0644 /etc/frigate-helper/frigate.env
[[ -e /etc/frigate-helper/secrets.env ]] || install -m 0600 /dev/null /etc/frigate-helper/secrets.env

printf 'HELPER_VERSION=%s\nCTID=%s\nINSTALLED_AT=%s\n' "$HELPER_VERSION" "$CTID" "$STAMP" >/etc/frigate-helper/proxmox-helper-managed
chmod 0644 /etc/frigate-helper/proxmox-helper-managed

cat >/usr/local/sbin/frigate-validate-config <<'EOF'
#!/usr/bin/env python3
"""Refuse to start Frigate unless every object detector runs on the Intel GPU
or, when one is mapped into the container, the Intel NPU.

Frigate falls back to a CPU detector when `detectors:` is missing, so a
missing or CPU detector is an error here, not a default.
"""
import os
import re
import sys

import yaml

PATHS = ("/opt/frigate/config/config.yml", "/opt/frigate/config/config.yaml")


def npu_mapped() -> bool:
    node = ""
    try:
        with open("/etc/frigate-helper/frigate.env", encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("FRIGATE_NPU_NODE="):
                    node = line.split("=", 1)[1].strip().strip('"')
    except OSError:
        return False
    return bool(node) and os.path.exists(node)


ALLOWED = re.compile(r"^(GPU(\.\d+)?|NPU)$" if npu_mapped() else r"^GPU(\.\d+)?$")
EXPECTED = "GPU or NPU" if npu_mapped() else "GPU"
GPU = ALLOWED


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def main() -> int:
    path = next((p for p in PATHS if os.path.isfile(p)), None)
    if path is None:
        print("No Frigate config found in /opt/frigate/config. Run: frigate-helper init-config", file=sys.stderr)
        return 1
    try:
        with open(path, encoding="utf-8") as handle:
            config = yaml.load(handle, Loader=Loader) or {}
    except yaml.YAMLError as error:
        print(f"{path} is not valid YAML: {error}", file=sys.stderr)
        return 1
    problems, found = [], 0
    detectors = config.get("detectors")
    if isinstance(detectors, dict):
        for name, detector in detectors.items():
            found += 1
            detector = detector or {}
            kind, device = detector.get("type"), str(detector.get("device", ""))
            if kind != "openvino" or not GPU.match(device):
                problems.append(f"detector '{name}' is type={kind} device={device or '<unset>'}; expected type=openvino device={EXPECTED}")
    models = config.get("models")
    if isinstance(models, list):
        for index, model in enumerate(models):
            for device in (model or {}).get("devices") or []:
                found += 1
                kind, _, target = str(device).partition(":")
                if kind != "openvino" or not GPU.match(target):
                    problems.append(f"models[{index}] uses device '{device}'; expected openvino:{EXPECTED}")
    if found == 0:
        problems.append("no object detector is defined, so Frigate would fall back to its CPU detector")
    if problems:
        for problem in problems:
            print(f"{path}: {problem}", file=sys.stderr)
        print(f"Detection must run on the Intel {EXPECTED}, never the CPU. Fix the detector config, then run: systemctl restart frigate", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
EOF
chmod 0755 /usr/local/sbin/frigate-validate-config

cat >/usr/local/sbin/frigate-run <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck disable=SC1091
. /etc/frigate-helper/frigate.env
api_publish="127.0.0.1:5000:5000"
[[ "${FRIGATE_API_BIND}" == 0.0.0.0 ]] && api_publish="5000:5000"
read -r -a extra_args <<<"${FRIGATE_EXTRA_DOCKER_ARGS:-}"
if [[ -n "${FRIGATE_NPU_NODE:-}" ]]; then
  extra_args+=(--device "${FRIGATE_NPU_NODE}:${FRIGATE_NPU_NODE}")
fi
if [[ -s /etc/frigate-helper/secrets.env ]]; then
  extra_args+=(--env-file /etc/frigate-helper/secrets.env)
fi
exec /usr/bin/docker run --rm --name frigate \
  --stop-timeout 30 \
  --shm-size "${FRIGATE_SHM_SIZE}" \
  --mount "type=tmpfs,target=/tmp/cache,tmpfs-size=${FRIGATE_TMPFS_BYTES}" \
  --device "${FRIGATE_GPU_NODE}:${FRIGATE_GPU_NODE}" \
  --env "EXTRA_GROUPS=${FRIGATE_RENDER_GID}" \
  --volume /opt/frigate/config:/config \
  --volume /media/frigate:/media/frigate \
  --volume /etc/localtime:/etc/localtime:ro \
  --publish 8971:8971 \
  --publish "${api_publish}" \
  --publish 8554:8554 \
  --publish 8555:8555/tcp \
  --publish 8555:8555/udp \
  --log-driver local --log-opt max-size=10m \
  "${extra_args[@]}" \
  "${FRIGATE_IMAGE}"
EOF
chmod 0755 /usr/local/sbin/frigate-run

cat >/usr/local/sbin/frigate-healthcheck <<'HEALTHCHECK'
#!/usr/bin/env bash
# No-CPU Frigate health check: the container is healthy, every detector is
# OpenVINO on the Intel GPU (or the NPU, when mapped) and holds that device
# node, and VAAPI decoding works on the GPU.
set -Eeuo pipefail
readonly API="http://127.0.0.1:5000/api"
readonly WAIT_SECONDS=900
# --no-restart: report only (used by the host's read-only --check).
NO_RESTART=0
[[ "${1:-}" == "--no-restart" ]] && NO_RESTART=1
# shellcheck disable=SC1091
. /etc/frigate-helper/frigate.env
ALLOWED_DEVICES='^GPU(\.[0-9]+)?$'
[[ -n "${FRIGATE_NPU_NODE:-}" ]] && ALLOWED_DEVICES='^(GPU(\.[0-9]+)?|NPU)$'
export ALLOWED_DEVICES

fail() {
  journalctl -u frigate -n 40 --no-pager >&2 || true
  echo "[ERROR] $*" >&2
  exit 1
}

wait_healthy() {
  local deadline=$((SECONDS + WAIT_SECONDS)) state initial restarts
  initial="$(systemctl show --property=NRestarts --value frigate 2>/dev/null || printf 0)"
  while (( SECONDS < deadline )); do
    systemctl is-failed --quiet frigate && { echo "frigate.service is in the failed state." >&2; return 1; }
    state="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' frigate 2>/dev/null || true)"
    case "$state" in
      healthy) return 0 ;;
      unhealthy) echo "The Frigate container reports unhealthy." >&2; return 1 ;;
    esac
    restarts="$(systemctl show --property=NRestarts --value frigate 2>/dev/null || printf 0)"
    if [[ "$initial" =~ ^[0-9]+$ && "$restarts" =~ ^[0-9]+$ ]] && (( restarts >= initial + 3 )); then
      echo "frigate.service restarted repeatedly while starting." >&2
      return 1
    fi
    sleep 5
  done
  echo "Frigate did not become healthy within ${WAIT_SECONDS} seconds." >&2
  return 1
}

check_api_detectors() {
  curl -fsS --max-time 10 "$API/config" | python3 -c '
import json, os, re, sys
config = json.load(sys.stdin)
allowed = re.compile(os.environ["ALLOWED_DEVICES"])
found = 0
for name, det in (config.get("detectors") or {}).items():
    found += 1
    kind, device = det.get("type"), str(det.get("device", ""))
    if kind != "openvino" or not allowed.match(device):
        sys.exit(f"Running detector {name} is type={kind} device={device}, not an allowed Intel device.")
for model in config.get("models") or []:
    for device in model.get("devices") or []:
        found += 1
        kind, _, target = str(device).partition(":")
        if kind != "openvino" or not allowed.match(target):
            sys.exit(f"Running model device {device} is not an allowed Intel device.")
if not found:
    sys.exit("The running config has no detectors.")
'
}

# Prints "<pid> <device>" for each running detector (device is GPU, NPU or ANY).
detector_pids() {
  local config stats
  config="$(curl -fsS --max-time 10 "$API/config")" || return 1
  stats="$(curl -fsS --max-time 10 "$API/stats")" || return 1
  python3 -c '
import json, sys
config, stats = json.loads(sys.argv[1]), json.loads(sys.argv[2])
devices = {name: str(d.get("device", "")) for name, d in (config.get("detectors") or {}).items()}
for name, det in (stats.get("detectors") or {}).items():
    if det.get("pid"):
        device = devices.get(name, "ANY")
        print(det["pid"], "NPU" if device == "NPU" else ("GPU" if device.startswith("GPU") else "ANY"))
' "$config" "$stats"
}

check_detectors_on_device() {
  local deadline=$((SECONDS + 180)) lines pid device fds want
  while (( SECONDS < deadline )); do
    lines="$(detector_pids 2>/dev/null || true)"
    if [[ -n "$lines" ]]; then
      while read -r pid device; do
        [[ "$pid" =~ ^[0-9]+$ ]] || return 1
        fds="$(docker exec frigate sh -c "ls -l /proc/${pid}/fd 2>/dev/null" || true)"
        case "$device" in
          NPU) want='/dev/accel/accel' ;;
          GPU) want='/dev/dri/renderD' ;;
          *) want='/dev/(dri/renderD|accel/accel)' ;;
        esac
        if ! grep -Eq "$want" <<<"$fds"; then
          echo "Detector process ${pid} (${device}) has no ${want}* node open." >&2
          return 1
        fi
        echo "Detector process ${pid} holds the Intel ${device} device node."
      done <<<"$lines"
      return 0
    fi
    sleep 5
  done
  echo "Frigate reported no running detector processes." >&2
  return 1
}

check_vaapi() {
  local output
  output="$(docker exec frigate vainfo --display drm --device "${FRIGATE_GPU_NODE}" 2>&1 || true)"
  if ! grep -q 'VAProfileH264' <<<"$output" || ! grep -qi 'VAEntrypointVLD' <<<"$output"; then
    printf '%s\n' "$output" | tail -n 15 >&2
    return 1
  fi
  grep -m1 -i 'Driver version' <<<"$output" || true
}

# Frigate downloads the face recognition models in the background on the first
# start with face_recognition enabled, but builds the recognizer before they
# arrive and never retries, so recognition silently returns nothing until the
# next restart. Restart once when the models are newer than the container.
check_face_models() {
  local enabled started landmark=/opt/frigate/config/model_cache/facedet/landmarkdet.yaml deadline
  enabled="$(curl -fsS --max-time 10 "$API/config" 2>/dev/null | python3 -c 'import json,sys; print("yes" if (json.load(sys.stdin).get("face_recognition") or {}).get("enabled") else "no")' 2>/dev/null || printf no)"
  [[ "$enabled" == yes ]] || return 0
  deadline=$((SECONDS + (NO_RESTART ? 0 : 180)))
  while [[ ! -s "$landmark" ]] && (( SECONDS < deadline )); do sleep 5; done
  [[ -s "$landmark" ]] || { echo "Face recognition is enabled but its models were not downloaded (Frigate needs internet access once)." >&2; return 1; }
  started="$(date -d "$(docker inspect -f '{{.State.StartedAt}}' frigate)" +%s 2>/dev/null || printf 0)"
  if (( $(stat -c %Y "$landmark") >= started )); then
    if (( NO_RESTART )); then
      echo "Face recognition models were downloaded after Frigate started; run 'frigate-helper restart' once so they load." >&2
      return 1
    fi
    echo "Face recognition models were downloaded after Frigate started; restarting once so they load."
    sleep 10
    systemctl restart frigate
    wait_healthy || return 1
  fi
  echo "Face recognition models are in place."
}

/usr/local/sbin/frigate-validate-config || fail "The Frigate config has a detector that is not on the Intel GPU/NPU."
systemctl is-active --quiet frigate || fail "frigate.service is not running."
echo "Waiting for the Frigate container to report healthy (first start can take a few minutes)"
wait_healthy || fail "Frigate did not start cleanly."
check_face_models || fail "Face recognition did not start cleanly."
version="$(curl -fsS --max-time 10 "$API/version" 2>/dev/null || true)"
[[ -n "$version" ]] || fail "The Frigate API did not answer on 127.0.0.1:5000."
echo "Frigate ${version} is running."
check_api_detectors || fail "The running Frigate config has a detector that is not on the Intel GPU/NPU."
check_detectors_on_device || fail "Object detection is not running on the Intel GPU/NPU."
check_vaapi || fail "VAAPI video decoding is not available on ${FRIGATE_GPU_NODE} inside the Frigate container."
echo "[OK] Frigate ${version} is healthy; detection runs on the Intel $(detector_pids | awk '{print $2}' | sort -u | paste -sd/ -) and video decoding on the Intel GPU."
HEALTHCHECK
chmod 0755 /usr/local/sbin/frigate-healthcheck

mkdir -p /usr/local/lib/frigate-helper
cat >/usr/local/lib/frigate-helper/immich-faces-to-frigate.py <<'IMMICHPY'
#!/usr/bin/env python3
"""Import face crops from Immich's people into Frigate's Face Library.

Installed by proxmox-frigate-helper. Run it in the LXC with:
  frigate-helper import-faces-immich
(it is copied into the Frigate container, which has cv2, numpy and requests).

Asks for the Immich URL and an Immich API key (hidden, never stored),
lists named people, then for each chosen person takes the largest, clearest
faces Immich found, crops them with a margin so only that person's face is
in the image, and uploads them to Frigate's /api/faces/<name>/register.
Frigate then finds the face in each crop and adds it to the library.
"""
import getpass
import re
import sys

import cv2
import numpy as np
import requests

FRIGATE = "http://127.0.0.1:5000/api"
MIN_FACE_PX = 120      # skip faces narrower than this in the preview image
MARGIN = 0.45          # extra space around the face box, per side
SCAN_ASSETS = 250      # how many of the person's photos to look through


def ask(prompt, default=None):
    val = input(f"{prompt}{f' [{default}]' if default is not None else ''}: ").strip()
    return val or (default if default is not None else "")


def main():
    base = ask("Immich URL (e.g. https://immich.example or http://10.0.0.x:2283)").rstrip("/")
    if not base.startswith("http"):
        sys.exit("The URL must start with http:// or https://")
    key = getpass.getpass("Immich API key (hidden): ").strip()
    s = requests.Session()
    s.headers["x-api-key"] = key
    api = base + "/api"

    r = s.get(f"{api}/people", params={"withHidden": "false", "size": 1000}, timeout=30)
    if r.status_code in (401, 403):
        sys.exit(f"Immich refused the key ({r.status_code}). It needs person.read, asset.read, asset.view and face.read.")
    r.raise_for_status()
    people = [p for p in r.json().get("people", []) if p.get("name")]
    if not people:
        sys.exit("No named people in Immich. Name people in Immich first.")
    people.sort(key=lambda p: p["name"].lower())
    for i, p in enumerate(people, 1):
        print(f"  {i:3}. {p['name']}")
    picks = ask("Numbers of the people to import (e.g. 1,4)")
    try:
        chosen = [people[int(x) - 1] for x in re.split(r"[ ,]+", picks) if x]
    except (ValueError, IndexError):
        sys.exit("Invalid selection.")
    count = int(ask("Faces per person", "8"))

    for person in chosen:
        default_name = person["name"].split()[0]
        name = ask(f"Name in Frigate for {person['name']}", default_name)
        name = re.sub(r"[^A-Za-z0-9 _-]", "", name).strip()
        if not name:
            print("  skipped (empty name)")
            continue
        print(f"\n{person['name']} -> {name}: looking through photos...")

        assets, page = [], 1
        while len(assets) < SCAN_ASSETS and page:
            r = s.post(f"{api}/search/metadata", json={"personIds": [person["id"]], "type": "IMAGE", "size": 100, "page": page}, timeout=60)
            r.raise_for_status()
            res = r.json().get("assets", {})
            assets += res.get("items", [])
            page = res.get("nextPage")
            page = int(page) if page else None

        candidates = []
        for a in assets[:SCAN_ASSETS]:
            fr = s.get(f"{api}/faces", params={"id": a["id"]}, timeout=30)
            if fr.status_code != 200:
                continue
            for f in fr.json():
                if (f.get("person") or {}).get("id") != person["id"]:
                    continue
                w = f["boundingBoxX2"] - f["boundingBoxX1"]
                h = f["boundingBoxY2"] - f["boundingBoxY1"]
                if f.get("imageWidth") and w >= MIN_FACE_PX * f["imageWidth"] / 1440:
                    candidates.append((w * h / (f["imageWidth"] * f["imageHeight"]), a["id"], f))
        candidates.sort(key=lambda c: c[0], reverse=True)
        print(f"  {len(candidates)} usable faces in {len(assets[:SCAN_ASSETS])} photos; uploading up to {count}")

        added = 0
        for _, asset_id, f in candidates:
            if added >= count:
                break
            tr = s.get(f"{api}/assets/{asset_id}/thumbnail", params={"size": "preview"}, timeout=60)
            if tr.status_code != 200:
                continue
            img = cv2.imdecode(np.frombuffer(tr.content, np.uint8), cv2.IMREAD_COLOR)
            if img is None:
                continue
            ih, iw = img.shape[:2]
            sx, sy = iw / f["imageWidth"], ih / f["imageHeight"]
            x1, y1 = f["boundingBoxX1"] * sx, f["boundingBoxY1"] * sy
            x2, y2 = f["boundingBoxX2"] * sx, f["boundingBoxY2"] * sy
            mx, my = (x2 - x1) * MARGIN, (y2 - y1) * MARGIN
            crop = img[max(0, int(y1 - my)):min(ih, int(y2 + my)), max(0, int(x1 - mx)):min(iw, int(x2 + mx))]
            if crop.size == 0 or (x2 - x1) < MIN_FACE_PX:
                continue
            ok, jpg = cv2.imencode(".jpg", crop, [int(cv2.IMWRITE_JPEG_QUALITY), 95])
            if not ok:
                continue
            up = requests.post(f"{FRIGATE}/faces/{name}/register", files={"file": ("face.jpg", jpg.tobytes(), "image/jpeg")}, timeout=60)
            msg = up.json().get("message", "") if up.headers.get("content-type", "").startswith("application/json") else up.text[:80]
            if up.status_code == 200:
                added += 1
                print(f"  + {added}/{count}")
            else:
                print(f"  - skipped one photo: {msg}")
        print(f"  {name}: added {added} faces")

    print("\nDone. Check them in Frigate > Face Library and delete any that are wrong.")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("\nCancelled.")
IMMICHPY
chmod 0644 /usr/local/lib/frigate-helper/immich-faces-to-frigate.py

cat >/usr/local/bin/frigate-helper <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck disable=SC1091
. /etc/frigate-helper/frigate.env

backup_config() {
  local dest="/var/backups/frigate-helper/config-$(date +%Y%m%d-%H%M%S).tar.gz"
  mkdir -p /var/backups/frigate-helper
  tar -C /opt/frigate -czf "$dest" --exclude=config/model_cache config
  echo "Backed up /opt/frigate/config (without model_cache) to ${dest}"
}

running_version() {
  curl -fsS --max-time 5 http://127.0.0.1:5000/api/version 2>/dev/null || printf 'unknown'
}

case "${1:-}" in
  status) systemctl status frigate --no-pager; docker ps --filter name=frigate ;;
  restart) systemctl restart frigate ;;
  logs) journalctl -u frigate -f ;;
  healthcheck) /usr/local/sbin/frigate-healthcheck ;;
  backup) backup_config ;;
  pull) docker pull "${FRIGATE_IMAGE}" ;;
  password)
    password="$(journalctl -u frigate --no-pager 2>/dev/null | grep -o 'Password: [^ ]*' | tail -n1 | cut -d' ' -f2 || true)"
    if [[ -n "$password" ]]; then
      printf 'Frigate admin user: admin\nLast generated password: %s\n' "$password"
    else
      echo "No generated password is in the journal. To reset it, add 'auth: {reset_admin_password: true}' to /opt/frigate/config/config.yml, restart, and run this again." >&2
      exit 1
    fi
    ;;
  init-config)
    if [[ -e /opt/frigate/config/config.yml || -e /opt/frigate/config/config.yaml ]]; then
      echo "A Frigate config already exists; leaving it unchanged."
      exit 0
    fi
    config_version="$(docker run --rm --entrypoint python3 --workdir /opt/frigate "${FRIGATE_IMAGE}" \
      -c '
try:
    from frigate.util.config import CURRENT_CONFIG_VERSION
except ImportError:
    from frigate.const import CURRENT_CONFIG_VERSION
print(CURRENT_CONFIG_VERSION)')"
    [[ "$config_version" =~ ^[0-9][0-9.a-z-]*$ ]] || { echo "Could not read the config version from ${FRIGATE_IMAGE}." >&2; exit 1; }
    detector_device=GPU
    [[ -n "${FRIGATE_NPU_NODE:-}" ]] && detector_device=NPU
    cat >/opt/frigate/config/config.yml <<CONFIG
mqtt:
  enabled: false

detectors:
  ov:
    type: openvino
    device: ${detector_device}

model:
  width: 300
  height: 300
  input_tensor: nhwc
  input_pixel_format: bgr
  path: /openvino-model/ssdlite_mobilenet_v2.xml
  labelmap_path: /openvino-model/coco_91cl_bkgr.txt

ffmpeg:
  hwaccel_args: preset-vaapi

cameras: {}

version: ${config_version}
CONFIG
    echo "Wrote /opt/frigate/config/config.yml (OpenVINO on ${detector_device}, VAAPI decoding, no cameras yet)."
    ;;
  set-detector)
    device="${2:-}"
    case "$device" in
      GPU) ;;
      NPU) [[ -n "${FRIGATE_NPU_NODE:-}" ]] || { echo "No NPU is mapped into this container. Run the host helper's --repair and choose to map the NPU." >&2; exit 1; } ;;
      *) echo "Usage: frigate-helper set-detector {GPU|NPU}" >&2; exit 2 ;;
    esac
    backup_config
    python3 - "$device" <<'PY'
import re, sys
path = "/opt/frigate/config/config.yml"
device = sys.argv[1]
lines = open(path, encoding="utf-8").read().split("\n")
inside, changed = False, 0
for i, line in enumerate(lines):
    if re.match(r"^detectors:\s*$", line):
        inside = True
        continue
    if inside and line and not line[0].isspace():
        inside = False
    if inside:
        match = re.match(r"^(\s+device:\s*)(\S+)(.*)$", line)
        if match:
            lines[i] = f"{match.group(1)}{device}{match.group(3)}"
            changed += 1
if not changed:
    sys.exit("No 'device:' lines found under a top-level 'detectors:' block; edit config.yml by hand.")
open(path, "w", encoding="utf-8").write("\n".join(lines))
print(f"Set {changed} detector(s) to {device}.")
PY
    /usr/local/sbin/frigate-validate-config
    systemctl reset-failed frigate 2>/dev/null || true
    systemctl restart frigate
    /usr/local/sbin/frigate-healthcheck
    ;;
  set-camera-login|set-login)
    name="${2:-}"
    encode=1
    [[ "${3:-}" == "--raw" ]] && encode=0
    [[ "$name" =~ ^[A-Za-z][A-Za-z0-9_]{0,30}$ && ( -z "${3:-}" || "${3:-}" == "--raw" ) ]] || { echo "Usage: frigate-helper set-camera-login NAME [--raw]   (letters, digits, _; e.g. FRONT_DOOR; --raw stores the values as typed, for MQTT or other non-URL logins)" >&2; exit 2; }
    name="${name^^}"
    [[ -t 0 ]] || { echo "Run this from an interactive shell; it prompts for the username and password." >&2; exit 1; }
    read -r -p "Username for ${name}: " cam_user
    read -r -s -p "Password for ${name} (not shown): " cam_pass
    printf '\n'
    [[ -n "$cam_user" && -n "$cam_pass" ]] || { echo "Username and password are both required." >&2; exit 1; }
    CAM_USER="$cam_user" CAM_PASS="$cam_pass" CAM_ENCODE="$encode" python3 - "$name" <<'PY'
import os, sys, urllib.parse
name = sys.argv[1]
path = "/etc/frigate-helper/secrets.env"
encode = os.environ["CAM_ENCODE"] == "1"
def value(raw):
    if not encode:
        if "\n" in raw:
            sys.exit("Values cannot contain line breaks.")
        return raw
    return urllib.parse.quote(raw, safe="")
values = {
    f"FRIGATE_{name}_USER": value(os.environ["CAM_USER"]),
    f"FRIGATE_{name}_PASSWORD": value(os.environ["CAM_PASS"]),
}
try:
    existing = [l for l in open(path, encoding="utf-8").read().splitlines() if l.split("=", 1)[0] not in values]
except FileNotFoundError:
    existing = []
old = os.umask(0o077)
with open(path, "w", encoding="utf-8") as handle:
    handle.write("\n".join(existing + [f"{k}={v}" for k, v in values.items()]) + "\n")
os.umask(old)
os.chmod(path, 0o600)
print(f"Saved FRIGATE_{name}_USER and FRIGATE_{name}_PASSWORD ({'URL-encoded, for stream URLs' if encode else 'as typed'}) to {path}.")
print(f"Use them in config.yml as {{FRIGATE_{name}_USER}} and {{FRIGATE_{name}_PASSWORD}}.")
PY
    echo "Restart Frigate to load them: frigate-helper restart"
    ;;
  import-faces-immich)
    [[ -t 0 ]] || { echo "Run this from an interactive shell; it prompts for the Immich address and API key." >&2; exit 1; }
    curl -fsS --max-time 10 http://127.0.0.1:5000/api/config | python3 -c 'import json,sys; sys.exit(0 if (json.load(sys.stdin).get("face_recognition") or {}).get("enabled") else 1)' \
      || { echo "Face recognition is not enabled. Add 'face_recognition: {enabled: true, model_size: large}' to config.yml and restart Frigate first." >&2; exit 1; }
    docker cp /usr/local/lib/frigate-helper/immich-faces-to-frigate.py frigate:/tmp/immich-faces-to-frigate.py >/dev/null
    docker exec -it -w /opt/frigate frigate python3 /tmp/immich-faces-to-frigate.py
    ;;
  expose-api)
    case "${2:-}" in
      on) bind=0.0.0.0 ;;
      off) bind=127.0.0.1 ;;
      *) echo "Usage: frigate-helper expose-api {on|off}   (port 5000, no login)" >&2; exit 2 ;;
    esac
    sed -i "s|^FRIGATE_API_BIND=.*|FRIGATE_API_BIND=\"${bind}\"|" /etc/frigate-helper/frigate.env
    systemctl restart frigate
    echo "Port 5000 now bound to ${bind}."
    ;;
  update)
    export DEBIAN_FRONTEND=noninteractive
    free_kib="$(df -Pk / | awk 'NR == 2 { print $4 }')"
    if [[ ! "$free_kib" =~ ^[0-9]+$ ]] || (( free_kib < 6 * 1024 * 1024 )); then
      echo "Less than 6 GiB free on /; free some space before updating (a new Frigate image needs room)." >&2
      exit 1
    fi
    printf 'Tip: running "frigate-lxc-helper.sh --update <CTID>" on the Proxmox host takes a snapshot first.\n\n'
    before_version="$(running_version)"
    before_image="$(docker image inspect -f '{{.Id}}' "${FRIGATE_IMAGE}" 2>/dev/null || true)"
    apt-get update
    apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade -y
    docker pull "${FRIGATE_IMAGE}"
    after_image="$(docker image inspect -f '{{.Id}}' "${FRIGATE_IMAGE}")"
    if [[ "$before_image" != "$after_image" ]]; then
      echo "A new Frigate image was pulled (was ${before_version}). Frigate migrates its config and database on first start."
      backup_config
    else
      echo "Frigate image is already current (${before_version})."
    fi
    systemctl reset-failed frigate 2>/dev/null || true
    systemctl restart frigate
    /usr/local/sbin/frigate-healthcheck
    docker image prune -f >/dev/null
    apt-get clean
    echo "Frigate version: ${before_version} -> $(running_version)"
    ;;
  *) printf 'Usage: frigate-helper {status|restart|logs|healthcheck|update|pull|backup|password|init-config|set-detector GPU|NPU|set-camera-login NAME [--raw]|import-faces-immich|expose-api on|off}\n' >&2; exit 2 ;;
esac
EOF
chmod 0755 /usr/local/bin/frigate-helper

cat >/usr/bin/update.new <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
exec /usr/local/bin/frigate-helper update "$@"
EOF
chmod 0755 /usr/bin/update.new
mv -f /usr/bin/update.new /usr/bin/update

GETTY_OVERRIDE="/etc/systemd/system/container-getty@1.service.d/override.conf"
mkdir -p "$(dirname "$GETTY_OVERRIDE")"
cat >"$GETTY_OVERRIDE" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
EOF

cat >/etc/profile.d/00-frigate-details.sh <<'EOF'
case "$-" in *i*) ;; *) return 0 ;; esac
. /etc/os-release
RESET=$'\033[0m'
CYAN=$'\033[1;36m'
GREEN=$'\033[1;32m'
printf '\n%sFrigate LXC Container%s\n' "$CYAN" "$RESET"
printf ' 🌐  Provided by: Personal Proxmox Helper | GitHub: exelaguilar\n'
printf ' 🖥️   OS: %s (%s)\n' "${PRETTY_NAME:-Debian}" "${VERSION_CODENAME:-unknown}"
printf ' 🏠  Hostname: %s\n' "$(hostname)"
printf ' 💡  IP Address: %s\n' "$(hostname -I | awk '{print $1}')"
printf ' 🎥  Web UI: https://%s:8971\n' "$(hostname -I | awk '{print $1}')"
printf ' ⚙️   Service: frigate-helper {status|logs|healthcheck|password}\n'
printf ' 🔄  Update this container: %supdate%s\n\n' "$GREEN" "$RESET"
EOF

cat >/etc/systemd/system/frigate.service <<'EOF'
[Unit]
Description=Frigate NVR (official Docker image, Intel GPU only)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target
StartLimitIntervalSec=900
StartLimitBurst=10

[Service]
Type=simple
ExecStartPre=/usr/local/sbin/frigate-validate-config
ExecStartPre=-/bin/sh -c '/usr/bin/docker rm -f frigate >/dev/null 2>&1 || true'
ExecStart=/usr/local/sbin/frigate-run
ExecStop=/usr/bin/docker stop --time 30 frigate
Restart=on-failure
RestartSec=30
TimeoutStartSec=0
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl restart container-getty@1.service
apt-get clean
IN_CONTAINER
  msg_ok "Installed Docker and the Frigate helper scripts"

  render_gid="$(pct exec "$target_ct" -- cat /etc/frigate-helper/render.gid | tr -d '[:space:]')"
  [[ "$render_gid" =~ ^[0-9]+$ ]] || die "Could not determine the LXC render-group GID for CT ${target_ct}."

  slot="$(render_dev_slot "$target_ct")"
  desired="path=${GPU_NODE},uid=0,gid=${render_gid},mode=0660"
  current="$(ct_config_value "$target_ct" "$slot")"
  [[ "$current" == "$desired" ]] || needs_restart=1
  npu_slot=""
  npu_desired=""
  if [[ -n "$NPU_NODE" ]]; then
    npu_slot="$(npu_dev_slot "$target_ct")"
    npu_desired="path=${NPU_NODE},uid=0,gid=${render_gid},mode=0660"
    [[ "$(ct_config_value "$target_ct" "$npu_slot")" == "$npu_desired" ]] || needs_restart=1
  fi
  features_need_change "$target_ct" && needs_restart=1
  if (( needs_restart )); then
    msg_info "Mapping the Intel GPU${NPU_NODE:+ and NPU} to the container's render group (GID ${render_gid})"
    pct exec "$target_ct" -- systemctl stop frigate.service >/dev/null 2>&1 || true
    if ct_running "$target_ct"; then
      pct shutdown "$target_ct" --timeout 60 >/dev/null 2>&1 || true
      if ct_running "$target_ct"; then run_quiet pct stop "$target_ct"; fi
    fi
    ensure_lxc_features "$target_ct"
    run_quiet pct set "$target_ct" "--${slot}" "$desired"
    if [[ -n "$NPU_NODE" ]]; then
      run_quiet pct set "$target_ct" "--${npu_slot}" "$npu_desired"
    fi
    run_quiet pct start "$target_ct"
    wait_for_ct "$target_ct" || die "CT ${target_ct} did not restart after applying its device mappings."
    msg_ok "Mapped ${GPU_NODE} as ${slot}${NPU_NODE:+ and ${NPU_NODE} as ${npu_slot}} (render group GID ${render_gid})"
  else
    msg_ok "Device mappings and LXC features already correct; no restart needed"
  fi

  pct exec "$target_ct" -- test -c "$GPU_NODE" || die "${GPU_NODE} is not present inside CT ${target_ct}."
  if [[ -n "$NPU_NODE" ]]; then
    pct exec "$target_ct" -- test -c "$NPU_NODE" || die "${NPU_NODE} is not present inside CT ${target_ct}."
  fi
  msg_info "Checking that Docker can run containers"
  pct exec "$target_ct" -- docker info >/dev/null 2>&1 || die "Docker is not working inside CT ${target_ct}. See: pct exec ${target_ct} -- journalctl -u docker -n 50"
  msg_ok "Docker is working"
  msg_info "Pulling the Frigate image (about 3 GB on first install)"
  run_quiet pct exec "$target_ct" -- /usr/local/bin/frigate-helper pull
  run_quiet pct exec "$target_ct" -- /usr/local/bin/frigate-helper init-config
  msg_ok "Pulled the Frigate image"
  msg_info "Starting Frigate"
  pct exec "$target_ct" -- systemctl enable frigate.service >/dev/null 2>&1
  pct exec "$target_ct" -- systemctl reset-failed frigate.service >/dev/null 2>&1 || true
  run_quiet pct exec "$target_ct" -- systemctl restart frigate.service
  msg_ok "Started Frigate"
  msg_info "Checking detection and video decoding on Intel hardware"
  local health=""
  if ! health="$(pct exec "$target_ct" -- /usr/local/sbin/frigate-healthcheck 2>&1)"; then
    printf '%s\n' "$health" >>"$LOG_FILE"
    msg_error "The Frigate health check failed:"
    printf '%s\n' "$health" | tail -n 25 >&2
    return 1
  fi
  printf '%s\n' "$health" >>"$LOG_FILE"
  health="$(sed -n 's/^\[OK\] //p' <<<"$health" | tail -n 1)"
  msg_ok "${health:-Frigate is healthy on Intel hardware}"
}

update_notes_version() {
  local ct="$1" description
  description="$(ct_config_value "$ct" description)"
  if [[ "$description" =~ ^Frigate\ NVR\;\ personal\ helper\ v[0-9.]+$ ]]; then
    pct set "$ct" --description "Frigate NVR; personal helper v${HELPER_VERSION}"
  fi
}

print_install_summary() {
  local target_ct="$1" ct_hostname="$2" root_password="${3:-}" ct_ip admin_password=""
  ct_ip="$(pct exec "$target_ct" -- hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
  admin_password="$(pct exec "$target_ct" -- /usr/local/bin/frigate-helper password 2>/dev/null | sed -n 's/^Last generated password: //p' || true)"
  local done_text="setup has been successfully initialized!"
  [[ "$ACTION" == repair ]] && done_text="repair completed successfully!"
  msg_ok "Completed successfully!"
  printf '\n%s%sFrigate %s%s\n' "$ICON_GO" "$GN" "$done_text" "$CL"
  printf '%s%sAccess it using the following URL:%s\n' "$ICON_INFO" "$YW" "$CL"
  printf '%s%shttps://%s:8971%s\n' "$ICON_GW" "$BGN" "${ct_ip:-<CT-IP>}" "$CL"
  if [[ -n "$admin_password" ]]; then
    setting_line "$ICON_KEY" "Frigate login" "admin / ${admin_password} (change it under Settings > Users)"
  else
    setting_line "$ICON_KEY" "Frigate login" "admin; show the password with: pct exec ${target_ct} -- frigate-helper password"
  fi
  if [[ "$API_BIND" == 0.0.0.0 ]]; then
    setting_line "$ICON_ARGS" "Home Assistant API (no login)" "http://${ct_ip:-<CT-IP>}:5000"
  else
    setting_line "$ICON_ARGS" "Port 5000 (no login)" "container-only"
  fi
  setting_line "$ICON_ID" "Container" "${target_ct} (${ct_hostname}), GPU ${GPU_NODE}, NPU ${NPU_NODE:-not mapped}"
  [[ -z "$root_password" ]] || setting_line "$ICON_KEY" "Root console password" "$root_password"
  printf '\n%sConfig:%s /opt/frigate/config/config.yml inside the CT. Add cameras in the web UI.\n' "$BOLD" "$CL"
  printf '%sRecordings:%s /media/frigate inside the CT (separate disk, excluded from vzdump backups).\n' "$BOLD" "$CL"
  printf '\n%sUseful commands (on this host):%s\n' "$BOLD" "$CL"
  printf '  bash %s --check %s      read-only health report\n' "$0" "$target_ct"
  printf '  bash %s --update %s     snapshot, then update Debian, Docker and Frigate\n' "$0" "$target_ct"
  printf '  pct exec %s -- frigate-helper {status|restart|logs|healthcheck|update|backup|password|set-detector|set-camera-login|import-faces-immich|expose-api}\n' "$target_ct"
  [[ -z "$SNAPSHOT_NAME" ]] || printf '  pct rollback %s %s   (undo; delete it when satisfied: pct delsnapshot %s %s)\n' "$target_ct" "$SNAPSHOT_NAME" "$target_ct" "$SNAPSHOT_NAME"
}

# ---------------------------------------------------------------------------
# --check: read-only diagnostics
# ---------------------------------------------------------------------------

check_report() {
  local level="$1"; shift
  case "$level" in
    ok) msg_ok "$*" ;;
    info) msg_note "$*" ;;
    *) msg_warn "$*"; CHECK_PROBLEMS=$((CHECK_PROBLEMS + 1)) ;;
  esac
}

run_check() {
  local ct="$1" value node slot mapped_gid render_gid snapshots
  validate_ctid_format "$ct"
  [[ -f "/etc/pve/lxc/${ct}.conf" ]] || die "LXC ${ct} does not exist on this node."
  ct_running "$ct" || die "LXC ${ct} is not running; nothing to inspect."
  msg_note "Read-only check of CT ${ct} ($(ct_config_value "$ct" hostname)); nothing will be changed."

  value="$(ct_marker_version "$ct")"
  if [[ -z "$value" ]]; then check_report warn "No helper marker (/etc/frigate-helper/proxmox-helper-managed)."
  elif [[ "$value" == "$HELPER_VERSION" ]]; then check_report ok "In-container scripts are from helper v${value}."
  else check_report warn "In-container scripts are from helper v${value}; this script is v${HELPER_VERSION}. Run --repair ${ct} to update them."
  fi

  if value="$(pct exec "$ct" -- /usr/local/sbin/frigate-validate-config 2>&1)"; then
    check_report ok "Config puts every detector on the Intel GPU/NPU (never the CPU)."
  else
    check_report warn "Config is not GPU-only: ${value}"
  fi

  value="$(pct exec "$ct" -- systemctl show frigate -p ActiveState --value 2>/dev/null || true)"
  if [[ "$value" == active ]]; then check_report ok "frigate.service is active."
  else check_report warn "frigate.service is '${value:-unknown}'."
  fi
  value="$(pct exec "$ct" -- systemctl show frigate -p NRestarts --value 2>/dev/null || true)"
  if [[ "$value" == 0 ]]; then check_report ok "Service restarts since last start: 0."
  else check_report warn "Service restarts since last start: ${value:-unknown}."
  fi
  value="$(pct exec "$ct" -- docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' frigate 2>/dev/null || true)"
  if [[ "$value" == healthy ]]; then check_report ok "Frigate container is healthy."
  else check_report warn "Frigate container health: '${value:-not running}'."
  fi
  value="$(pct exec "$ct" -- curl -fsS --max-time 5 http://127.0.0.1:5000/api/version 2>/dev/null || true)"
  if [[ -n "$value" ]]; then check_report ok "Running Frigate version: ${value}."
  else check_report warn "The Frigate API did not answer on 127.0.0.1:5000."
  fi
  value="$(pct exec "$ct" -- bash -c '. /etc/frigate-helper/frigate.env; printf "%s|%s" "$FRIGATE_IMAGE" "$FRIGATE_API_BIND"' 2>/dev/null || true)"
  check_report info "Image: ${value%%|*}; port 5000 bound to: ${value##*|}."

  node="$(ct_mapped_render_node "$ct")"
  slot="$(render_dev_slot "$ct")"
  mapped_gid="$(ct_config_value "$ct" "$slot" | tr ',' '\n' | sed -n 's/^gid=//p')"
  render_gid="$(pct exec "$ct" -- getent group render 2>/dev/null | cut -d: -f3 || true)"
  if [[ -n "$node" ]] && is_intel_render_node "$node"; then check_report ok "${slot} maps Intel render node ${node}."
  else check_report warn "No Intel render node mapping found (found '${node:-none}')."
  fi
  if [[ -n "$mapped_gid" && "$mapped_gid" == "$render_gid" ]]; then check_report ok "Mapping GID ${mapped_gid} matches the container render group."
  else check_report warn "Mapping GID '${mapped_gid:-unset}' does not match container render group '${render_gid:-unknown}'."
  fi
  node="$(ct_mapped_npu_node "$ct")"
  if [[ -n "$node" ]] && is_intel_npu_node "$node"; then check_report ok "$(npu_dev_slot "$ct") maps Intel NPU ${node}."
  elif [[ -n "$node" ]]; then check_report warn "NPU mapping ${node} is not an Intel NPU on this host."
  elif find_intel_npu_node >/dev/null; then check_report info "The host has an Intel NPU that this CT does not use (map it with --repair)."
  fi

  if value="$(pct exec "$ct" -- /usr/local/sbin/frigate-healthcheck --no-restart 2>&1)"; then
    check_report ok "Health check passed: $(tail -n1 <<<"$value")"
  else
    check_report warn "Health check failed: $(tail -n1 <<<"$value")"
  fi

  value="$(pct exec "$ct" -- df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 6 * 1024 * 1024 )); then check_report ok "Root disk free: $((value / 1024 / 1024)) GiB."
  else check_report warn "Root disk free is low or unknown (${value:-?} KiB); updates need 6 GiB."
  fi
  value="$(pct exec "$ct" -- df -Pk /media/frigate 2>/dev/null | awk 'NR == 2 { printf "%d GiB used of %d GiB", $3/1048576, $2/1048576 }' || true)"
  check_report info "Recordings (/media/frigate): ${value:-unknown}."

  snapshots="$(pct listsnapshot "$ct" 2>/dev/null | grep -vc 'current' || true)"
  check_report info "Snapshots: ${snapshots:-0}."

  printf '\n'
  if (( CHECK_PROBLEMS == 0 )); then
    msg_ok "No problems found."
  else
    msg_warn "${CHECK_PROBLEMS} item(s) need attention."
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

check_root
case "$#" in
  0) ;;
  1) usage ;;
  2)
    case "$1" in
      --repair) ACTION=repair ;;
      --update) ACTION=update ;;
      --check) ACTION=check ;;
      *) usage ;;
    esac
    TARGET_CT="$2"
    ;;
  *) usage ;;
esac
pve_check
arch_check
for required in pct pvesh pvesm pveam whiptail openssl; do
  command -v "$required" >/dev/null 2>&1 || die "Required command not found: ${required}."
done

if [[ "$ACTION" == check ]]; then
  if run_check "$TARGET_CT" && (( CHECK_PROBLEMS == 0 )); then exit 0; fi
  exit 1
fi

[[ -t 0 && -t 1 ]] || die "Run this helper from an interactive Proxmox shell."
ssh_check
header_info
host_gpu_check

if [[ "$ACTION" != update ]] && ! pct help set 2>&1 | grep -Eq -- '--dev|dev\[n\]'; then
  die "This Proxmox version does not advertise pct --dev[n] device mapping. Upgrade Proxmox VE before using this installer."
fi

if [[ "$ACTION" == update ]]; then
  CTID="$TARGET_CT"
  validate_existing_ct "$CTID" update
  if ! whiptail --backtitle "$BACKTITLE" --title "UPDATE CONTAINER" \
    --yes-button "Update" --no-button "Cancel" \
    --yesno "Snapshot CT ${CTID} (${EXISTING_HOSTNAME}), then run its in-container update?

The update upgrades Debian and Docker, pulls the newest Frigate stable image, backs up the Frigate config if the image changed, restarts Frigate, and runs the GPU-only health check. If the check fails, the snapshot is your rollback point." 15 78; then
    exit_script
  fi
  take_snapshot "$CTID" update
  CT_TOUCHED=1
  msg_info "Updating Debian, Docker and the Frigate image, then checking health"
  run_quiet pct exec "$CTID" -- /usr/local/bin/frigate-helper update
  msg_ok "Updated CT ${CTID}; detection and decoding passed on Intel hardware"
  [[ -z "$SNAPSHOT_NAME" ]] || msg_note "When satisfied, remove the snapshot: pct delsnapshot ${CTID} ${SNAPSHOT_NAME}"
  exit 0
fi

if [[ "$ACTION" == repair ]]; then
  CTID="$TARGET_CT"
  validate_existing_ct "$CTID" repair
  API_BIND="$(pct exec "$CTID" -- bash -c '. /etc/frigate-helper/frigate.env 2>/dev/null; printf "%s" "${FRIGATE_API_BIND:-127.0.0.1}"' 2>/dev/null || printf '127.0.0.1')"
  if [[ -z "$NPU_NODE" ]] && HOST_NPU="$(find_intel_npu_node)"; then
    if whiptail --backtitle "$BACKTITLE" --title "INTEL NPU FOUND" \
      --yesno "This host has an Intel NPU (${HOST_NPU}) that CT ${CTID} does not use yet.

Map it into the container? Frigate recommends the NPU for object detection on Core Ultra chips, which leaves the GPU for video decoding and other work. Your detector config is not changed; switch it afterwards with: frigate-helper set-detector NPU" 14 78; then
      NPU_NODE="$HOST_NPU"
    fi
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "REPAIR EXISTING CONTAINER" \
    --yes-button "Repair" --no-button "Cancel" --scrolltext \
    --yesno "Reinstall Docker and the helper scripts inside CT ${CTID} (${EXISTING_HOSTNAME})?

- A snapshot is taken first (you can roll back).
- Replaced helper files are backed up to /var/backups/frigate-helper/ in the CT.
- Your Frigate config, database and recordings are not touched.
- GPU node: ${GPU_NODE}; NPU node: ${NPU_NODE:-not mapped}. The CT restarts only if its mappings or features need changes.
- Frigate is unavailable while it restarts.

No new container will be created." 18 80; then
    exit_script
  fi
  take_snapshot "$CTID" repair
  CT_TOUCHED=1
  install_frigate "$CTID"
  update_notes_version "$CTID"
  print_install_summary "$CTID" "$(ct_config_value "$CTID" hostname)"
  exit 0
fi

GPU_NODE="$(find_intel_render_node)" || die "No Intel /dev/dri/renderD* node was found on the host. No changes made."
msg_ok "Intel render node: ${GPU_NODE}"
if NPU_NODE="$(find_intel_npu_node)"; then
  msg_ok "Intel NPU: ${NPU_NODE} (object detection will use it by default)"
else
  NPU_NODE=""
fi
start_script

AUTO_ID="$(available_id)"
NET_IP="dhcp"
GATEWAY=""
VLAN=""
if [[ "$MODE" == advanced ]]; then
  NEW_CTID="$(ask_default 'Container ID (CTID)' "$AUTO_ID")"
  validate_new_id "$NEW_CTID"
  CT_HOSTNAME="$(ask_default 'Container hostname' 'frigate')"
  CORES="$(ask_default 'CPU cores' '6')"
  MEMORY="$(ask_default 'RAM (MiB)' '8192')"
  SWAP="$(ask_default 'Swap (MiB)' '2048')"
  ROOTFS_GB="$(ask_default 'Root disk for Debian, Docker and the Frigate image (GiB)' "$DEFAULT_ROOTFS_GB")"
  MEDIA_GB="$(ask_default 'Recordings disk mounted at /media/frigate (GiB)' "$DEFAULT_MEDIA_GB")"
  BRIDGE="$(ask_default 'Network bridge' 'vmbr0')"
  NET_IP="$(ask_default 'IPv4 address with prefix (e.g. 10.0.0.60/24), or dhcp' 'dhcp')"
  if [[ "$NET_IP" != dhcp ]]; then
    GATEWAY="$(ask_default 'IPv4 gateway' '')"
  fi
  VLAN="$(ask_default 'VLAN tag (blank for none)' '')"
  if whiptail --backtitle "$BACKTITLE" --title "HOME ASSISTANT PORT" --defaultno \
    --yesno "Expose Frigate's unauthenticated API (port 5000) on your LAN?

The Home Assistant Frigate integration can use it without a login. Anyone who can reach port 5000 gets full control of Frigate, so only say Yes on a trusted network. No keeps port 5000 inside the container; Home Assistant can still use port 8971 with a Frigate user." 15 78; then
    API_BIND="0.0.0.0"
  fi
  if [[ -n "$NPU_NODE" ]] && ! whiptail --backtitle "$BACKTITLE" --title "OBJECT DETECTION DEVICE" \
    --yes-button "NPU" --no-button "GPU" \
    --yesno "Run object detection on the Intel NPU (${NPU_NODE}) or the GPU?

Frigate recommends the NPU on Core Ultra chips; video decoding stays on the GPU either way. Detection never runs on the CPU." 12 78; then
    NPU_NODE=""
  fi
else
  NEW_CTID="$AUTO_ID"
  CT_HOSTNAME='frigate'
  CORES=6
  MEMORY=8192
  SWAP=2048
  ROOTFS_GB=$DEFAULT_ROOTFS_GB
  MEDIA_GB=$DEFAULT_MEDIA_GB
  BRIDGE='vmbr0'
fi

for value_name in CORES MEMORY SWAP ROOTFS_GB MEDIA_GB; do
  value="${!value_name}"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$value_name must be a whole number."
done
CORES=$((10#$CORES))
MEMORY=$((10#$MEMORY))
SWAP=$((10#$SWAP))
ROOTFS_GB=$((10#$ROOTFS_GB))
MEDIA_GB=$((10#$MEDIA_GB))
(( CORES >= 2 && CORES <= 128 )) || die "CPU cores must be between 2 and 128."
(( MEMORY >= 4096 && MEMORY <= 98304 )) || die "RAM must be between 4096 and 98304 MiB."
(( SWAP <= 32768 )) || die "Swap must be no more than 32768 MiB."
(( ROOTFS_GB >= MIN_ROOTFS_GB && ROOTFS_GB <= 512 )) || die "Root disk must be between ${MIN_ROOTFS_GB} and 512 GiB."
(( MEDIA_GB >= MIN_MEDIA_GB && MEDIA_GB <= 65536 )) || die "Recordings disk must be between ${MIN_MEDIA_GB} and 65536 GiB."
[[ "$CT_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die "Invalid hostname (letters, digits, and inner hyphens; max 63 characters)."
[[ "$BRIDGE" =~ ^[a-zA-Z0-9_.:-]{1,15}$ ]] || die "Invalid bridge interface name."
if [[ -d "/sys/class/net/${BRIDGE}/bridge" ]]; then
  :
elif command -v ovs-vsctl >/dev/null 2>&1 && ovs-vsctl br-exists "$BRIDGE" >/dev/null 2>&1; then
  :
else
  die "'$BRIDGE' is not an existing Linux or Open vSwitch bridge on this host."
fi
NET0="name=eth0,bridge=${BRIDGE}"
if [[ "$NET_IP" == dhcp ]]; then
  NET0+=",ip=dhcp"
else
  NET_ADDR="${NET_IP%/*}"
  NET_PREFIX="${NET_IP##*/}"
  [[ "$NET_IP" == */* && "$NET_PREFIX" =~ ^[0-9]{1,2}$ ]] && valid_ipv4 "$NET_ADDR" && (( 10#$NET_PREFIX >= 8 && 10#$NET_PREFIX <= 32 )) \
    || die "Invalid IPv4 address/prefix '${NET_IP}'. Use a form like 10.0.0.60/24, or dhcp."
  valid_ipv4 "$GATEWAY" || die "Invalid IPv4 gateway '${GATEWAY}'."
  NET0+=",ip=${NET_IP},gw=${GATEWAY}"
fi
if [[ -n "$VLAN" ]]; then
  [[ "$VLAN" =~ ^[0-9]{1,4}$ ]] && (( 10#$VLAN >= 1 && 10#$VLAN <= 4094 )) || die "VLAN tag must be between 1 and 4094."
  NET0+=",tag=$((10#$VLAN))"
fi

ROOT_STORAGE="$(choose_storage 'Container disks (root + recordings)' rootdir local-lvm "$((ROOTFS_GB + MEDIA_GB + MIN_ROOT_STORAGE_FREE_GB))")"
TEMPLATE_STORAGE="$(choose_storage 'Debian template' vztmpl local "$MIN_TEMPLATE_STORAGE_FREE_GB")"

msg_info "Refreshing the Proxmox template catalog"
run_quiet pveam update
TEMPLATE="$(pveam available --section system | awk 'NF >= 2 && $2 ~ /^debian-13-standard_.*_amd64\.tar\.(zst|gz|xz)$/ { print $2 }' | sort -V | tail -n1)"
[[ -n "$TEMPLATE" ]] || die "Could not find a Debian 13 amd64 LXC template."
TEMPLATE_VOL="${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}"
TEMPLATE_PATH="$(pvesm path "$TEMPLATE_VOL" 2>/dev/null || true)"
TEMPLATE_PRESENT=0
if [[ -n "$TEMPLATE_PATH" && -f "$TEMPLATE_PATH" ]]; then TEMPLATE_PRESENT=1; fi
msg_ok "Found template ${TEMPLATE}"

DETECT_DEVICE=GPU; [[ -z "$NPU_NODE" ]] || DETECT_DEVICE=NPU
echo_settings

PLAN="Create a NEW container with these settings?

CTID ${NEW_CTID} (${CT_HOSTNAME}) · ${CORES} cores · ${MEMORY} MiB RAM · ${SWAP} MiB swap
Root disk: ${ROOTFS_GB} GiB on ${ROOT_STORAGE}
Recordings: ${MEDIA_GB} GiB on ${ROOT_STORAGE} at /media/frigate (not in vzdump backups)
Network: ${NET0}
GPU render node: ${GPU_NODE}    NPU: ${NPU_NODE:-not used}
Port 5000 (no login): $([[ "$API_BIND" == 0.0.0.0 ]] && printf 'exposed on LAN' || printf 'container-only')

Template: ${TEMPLATE} ($([[ "$TEMPLATE_PRESENT" == 1 ]] && printf 'already cached' || printf 'will download to %s' "$TEMPLATE_STORAGE"))
Frigate: ${FRIGATE_IMAGE_DEFAULT} (~3 GB, pulled during install)
Validation: detection on the Intel ${DETECT_DEVICE}, VAAPI decoding on the GPU; install stops on failure and never uses CPU detection.

Nothing is created or downloaded until you confirm. Existing guests are not modified."
if ! whiptail --backtitle "$BACKTITLE" --title "CONFIRM SETTINGS" \
  --yes-button "Create LXC" --no-button "Cancel" --scrolltext --yesno "$PLAN" 24 80; then
  exit_script
fi
printf '%s%sCreating a Frigate LXC using the above %s settings%s\n' "$ICON_GO" "$BOLD$BL" "$MODE" "$CL"

if (( TEMPLATE_PRESENT == 0 )); then
  msg_info "Downloading Debian template ${TEMPLATE}"
  run_quiet pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
  TEMPLATE_PATH="$(pvesm path "$TEMPLATE_VOL" 2>/dev/null || true)"
  [[ -n "$TEMPLATE_PATH" && -f "$TEMPLATE_PATH" ]] || die "Template download completed but the archive is missing from ${TEMPLATE_STORAGE}."
  msg_ok "Downloaded Debian template to ${TEMPLATE_STORAGE}"
fi

ROOT_PASSWORD="$(openssl rand -hex 20)"

msg_info "Creating LXC container ${NEW_CTID}"
run_quiet pct create "$NEW_CTID" "$TEMPLATE_VOL" \
  --description "Frigate NVR; personal helper v${HELPER_VERSION}" \
  --features nesting=1,keyctl=1 \
  --ostype debian \
  --hostname "$CT_HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${ROOT_STORAGE}:${ROOTFS_GB}" \
  --mp0 "${ROOT_STORAGE}:${MEDIA_GB},mp=/media/frigate,backup=0" \
  --net0 "$NET0" \
  --tags nvr \
  --unprivileged 1 \
  --onboot 1
CTID="$NEW_CTID"
CT_TOUCHED=1

msg_ok "Created LXC container ${CTID}"

msg_info "Starting LXC container"
run_quiet pct start "$CTID"
wait_for_ct "$CTID" || die "CT ${CTID} did not become ready."
printf 'root:%s\n' "$ROOT_PASSWORD" | pct exec "$CTID" -- chpasswd
msg_ok "Started LXC container"

install_frigate "$CTID"

print_install_summary "$CTID" "$CT_HOSTNAME" "$ROOT_PASSWORD"
