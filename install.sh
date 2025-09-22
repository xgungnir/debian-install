#!/usr/bin/env bash
set -euo pipefail

# =============================================================
# Debian 12 LUKS+LVM (ext4 root) installer (BIOS/Legacy)
# Refactor: modular functions following install-new.sh structure
# Preserves all behavior of the original script
# Usage: install.sh <yaml_config_file>
# Config: YAML format with yq parsing
# =============================================================

# -----------------------------
# Logging helpers
# -----------------------------
info() { echo "[INFO] $*"; }
warn() { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; }

# -----------------------------
# Check command line arguments
# -----------------------------

# Require exactly one argument (config file)
if [[ $# -ne 1 ]]; then
  cat <<EOF
Usage: $0 <config_file>

Example: $0 install.yaml

The config file should be in YAML format with the following required fields:
  luks_passphrase       - LUKS encryption passphrase
  hostname              - System hostname for installed system
  pubkey                - SSH public key (single line)
  installer_password    - SSH password for installer session
  mirror_url            - Debian APT mirror URL
  dropbear_port         - SSH port for initramfs unlock
  dns                   - DNS servers (space-separated)
  root_password_hash    - Hashed root password (generate with: openssl passwd -6)

Example YAML config:
  luks_passphrase: "your_passphrase"
  hostname: "debian-host"
  pubkey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI..."
  installer_password: "debian2000"
  mirror_url: "http://mirrors.tuna.tsinghua.edu.cn/debian"
  dropbear_port: 2222
  dns: "119.29.29.29 223.5.5.5"
  root_password_hash: "$6$salt$hash..."
EOF
  exit 1
fi

CONFIG_FILE="$1"

# -----------------------------
# Load and validate config file
# -----------------------------
load_config() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    error "Config file not found: $CONFIG_FILE"
    exit 1
  fi
  
  info "Loading YAML configuration from: $CONFIG_FILE"
  
  # Parse YAML config with yq and load into bash variables
  
  # Test if file is valid YAML
  local _yq_err_file
  _yq_err_file="$(mktemp)"
  if ! yq '.' "$CONFIG_FILE" >/dev/null 2>"$_yq_err_file"; then
    local _yq_err_msg
    _yq_err_msg="$(cat "$_yq_err_file" || true)"
    rm -f "$_yq_err_file"
    error "Parsing error in YAML: $CONFIG_FILE"
    [[ -n "$_yq_err_msg" ]] && error "yq error: $_yq_err_msg"
    error "Please check the syntax and format."
    exit 1
  fi
  rm -f "$_yq_err_file"
  
  # Load YAML values into bash variables
  LUKS_PASSPHRASE=$(yq -r '.luks_passphrase // ""' "$CONFIG_FILE")
  NEW_HOSTNAME=$(yq -r '.hostname // ""' "$CONFIG_FILE")
  PUBKEY=$(yq -r '.pubkey // ""' "$CONFIG_FILE")
  INSTALLER_PASSWORD=$(yq -r '.installer_password // ""' "$CONFIG_FILE")
  MIRROR_URL=$(yq -r '.mirror_url // ""' "$CONFIG_FILE")
  DROPBEAR_PORT=$(yq -r '.dropbear_port // ""' "$CONFIG_FILE")
  DNS=$(yq -r '.dns // ""' "$CONFIG_FILE")
  ROOT_PASSWORD_HASH=$(yq -r '.root_password_hash // ""' "$CONFIG_FILE")
  
  # Export variables for use in other functions
  export LUKS_PASSPHRASE NEW_HOSTNAME PUBKEY INSTALLER_PASSWORD
  export MIRROR_URL DROPBEAR_PORT DNS ROOT_PASSWORD_HASH
}

validate_config() {
  local errors=()
  
  [[ -z "${LUKS_PASSPHRASE:-}" ]] && errors+=("LUKS_PASSPHRASE is required")
  [[ -z "${NEW_HOSTNAME:-}" ]] && errors+=("NEW_HOSTNAME is required")
  [[ -z "${PUBKEY:-}" ]] && errors+=("PUBKEY is required")
  [[ -z "${INSTALLER_PASSWORD:-}" ]] && errors+=("INSTALLER_PASSWORD is required")
  [[ -z "${MIRROR_URL:-}" ]] && errors+=("MIRROR_URL is required")
  [[ -z "${DROPBEAR_PORT:-}" ]] && errors+=("DROPBEAR_PORT is required")
  [[ -z "${DNS:-}" ]] && errors+=("DNS is required")
  [[ -z "${ROOT_PASSWORD_HASH:-}" ]] && errors+=("ROOT_PASSWORD_HASH is required")
  
  # Validate ROOT_PASSWORD_HASH format
  if [[ -n "${ROOT_PASSWORD_HASH:-}" && "${ROOT_PASSWORD_HASH}" != \$6\$* ]]; then
    errors+=("ROOT_PASSWORD_HASH must be SHA-512 format (\$6\$...)")
  fi
  
  # Validate DROPBEAR_PORT
  if ! [[ "${DROPBEAR_PORT:-}" =~ ^[0-9]+$ ]] || (( DROPBEAR_PORT < 1 || DROPBEAR_PORT > 65535 )); then
    errors+=("DROPBEAR_PORT must be a number between 1-65535")
  fi
  
  # Simple validation for DNS (space-separated IPv4 addresses)
  for ip in ${DNS:-}; do
    if ! [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      errors+=("DNS entry '$ip' is not a valid IPv4 address")
    fi
  done
  
  if [[ ${#errors[@]} -gt 0 ]]; then
    error "Configuration validation failed:"
    printf "  - %s\n" "${errors[@]}"
    echo
    echo "Please fix the YAML config file: $CONFIG_FILE"
    echo "Ensure all required fields are present and correctly formatted."
    exit 1
  fi
}

mask_value() {
  local val="$1"
  local len=${#val}
  if (( len <= 4 )); then
    printf "****"
  else
    printf "%s***" "${val:0:2}"
  fi
}

display_config_summary() {
  echo
  info "Configuration Summary:"
  echo "  Hostname:           ${NEW_HOSTNAME}"
  echo "  Mirror URL:         ${MIRROR_URL}"
  echo "  Dropbear Port:      ${DROPBEAR_PORT}"
  echo "  DNS Servers:        ${DNS}"
  echo "  LUKS Passphrase:    $(mask_value "$LUKS_PASSPHRASE")"
  echo "  Installer Password: $(mask_value "$INSTALLER_PASSWORD")"
  echo "  Root Password:      [HASHED - SHA-512]"
  echo "  SSH Public Key:     ${PUBKEY:0:30}..."
  echo
  
  read -r -p "Proceed with installation using these settings? [y/N]: " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    info "Installation cancelled by user."
    exit 0
  fi
  echo
}

PRESEED_PATH="/boot/preseed.cfg"
AUTHKEYS_PATH="/boot/authorized_keys"
GRUB_LABEL="Debian 12 LUKS+LVM (ext4 root) installer (netboot)"

# Will be populated during detection
ROOT_SRC=""
DISK=""
IFACE=""
MAC=""
MTU=""
IP4_CIDR=""
IP4_ADDR=""
IP4_PREFIX=""
IP4_MASK=""
GW4=""
IP6_CIDR=""
IP6_ADDR=""
GW6=""
DNS=""
# Detected DNS from current system (for information only)
DETECTED_DNS=""
CUR_HOSTNAME=""
CONSOLE_ARGS=""
EARLY_IPv4=""
KERNEL_LOCAL=""
INITRD_LOCAL=""
GRUB_KERNEL_PATH=""
GRUB_INITRD_PATH=""
INITRD_ORIGINAL=""

# Detected NIC kernel module name (populated in detect_system)
NIC_MODULE=""



# -----------------------------
# Cleanup from previous runs
# -----------------------------
cleanup_previous() {
  info "Cleaning up files from previous script runs..."
  
  # Only clean installer-specific files, not system files
  rm -f "$PRESEED_PATH" "$AUTHKEYS_PATH"
  rm -f /boot/debian-installer-vmlinuz
  rm -f /boot/debian-installer-initrd.gz
  rm -f /boot/debian-installer-initrd.gz.original
  rm -f /etc/grub.d/40_debian_installer


  
  info "Cleanup completed safely"
}

# -----------------------------
# Requirements and safety checks
# -----------------------------
check_requirements() {
  if [[ $EUID -ne 0 ]]; then
    error "This script must be run as root."
    exit 1
  fi

  if command -v netplan >/dev/null 2>&1; then
    warn "Ubuntu/netplan system detected. This script will not modify current network config."
    warn "Network issues after running are likely due to existing netplan config, not this script."
    echo
    read -p "Press Enter to continue or Ctrl+C to abort..."
    echo
  fi

  if [[ -d /sys/firmware/efi ]]; then
    error "This host is booted in UEFI mode. This script is BIOS/legacy-only."
    exit 1
  fi

  info "Installing required packages..."
  apt update
  apt install -y curl util-linux iproute2 grub-pc gawk gzip cpio yq
}

# -----------------------------
# Helper: CIDR to netmask
# -----------------------------
cidr_to_netmask() {
  local cidr="${1#*/}"
  local mask=""
  local full=$(( cidr/8 ))
  local part=$(( cidr%8 ))
  for ((i=0;i<4;i++)); do
    if (( i < full )); then
      mask+="255"
    elif (( i == full )); then
      mask+=$(( 256 - 2**(8-part) ))
    else
      mask+="0"
    fi
    [[ $i -lt 3 ]] && mask+="."
  done
  echo "$mask"
}

# -----------------------------
# Detect system configuration
# -----------------------------
detect_system() {
  info "Note: Detecting current network settings; the script will not alter current system network config."

  ROOT_SRC="$(findmnt -no SOURCE /)"
  local ROOT_PART
  ROOT_PART="$(basename "$ROOT_SRC")"
  local PARENT_DISK
  PARENT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" || true)"
  if [[ -z "${PARENT_DISK:-}" ]]; then
    local REAL_ROOT
    REAL_ROOT="$(readlink -f /dev/root || true)"
    if [[ -n "$REAL_ROOT" ]]; then
      PARENT_DISK="$(lsblk -no PKNAME "$REAL_ROOT" || true)"
    fi
  fi
  if [[ -z "${PARENT_DISK:-}" ]]; then
    error "Unable to determine parent disk for $ROOT_SRC."
    exit 1
  fi
  DISK="/dev/${PARENT_DISK}"

  IFACE="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
  if [[ -z "${IFACE:-}" ]]; then
    IFACE="$(ls /sys/class/net | grep -v '^lo$' | head -n1 || true)"
  fi
  if [[ -z "${IFACE:-}" ]]; then
    error "Could not detect a network interface."
    exit 1
  fi

  MAC="$(cat "/sys/class/net/$IFACE/address")"
  MTU="$(cat "/sys/class/net/$IFACE/mtu")"

  IP4_CIDR="$(ip -4 addr show dev "$IFACE" | awk '/inet /{print $2; exit}')"
  GW4="$(ip -4 route show default 2>/dev/null | awk '/default/{print $3; exit}')"
  IP4_ADDR="${IP4_CIDR%/*:-}"
  IP4_PREFIX="${IP4_CIDR#*/}"
  IP4_MASK="$(cidr_to_netmask "${IP4_CIDR:-0/0}")"

  # Improved IPv6 detection with timeout and error handling
  IP6_CIDR=""
  GW6=""
  if timeout 5 ip -6 addr show dev "$IFACE" >/dev/null 2>&1; then
    IP6_CIDR="$(timeout 5 ip -6 addr show dev "$IFACE" 2>/dev/null | grep 'inet6.*scope global' | grep -v 'deprecated\|tentative' | awk '{print $2}' | head -1 || true)"
    if [[ -n "${IP6_CIDR:-}" ]]; then
      # Check if this is a /128 address (single host assignment)
      # VPS providers often assign /128 but expect /64 configuration
      if [[ "$IP6_CIDR" == */128 ]]; then
        info "Detected /128 IPv6 address - will convert to /64 for proper subnet configuration"
        # Convert /128 to /64 for proper subnet configuration
        IP6_CIDR="${IP6_CIDR%/128}/64"
      fi
      
      local GW6_LINE
      GW6_LINE="$(timeout 5 ip -6 route show default 2>/dev/null | awk '/default via/{print; exit}' || true)"
      GW6="$(awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}' <<<"$GW6_LINE" 2>/dev/null || true)"
      if [[ "${GW6:-}" =~ ^fe80: ]]; then
        [[ "$GW6" == *%* ]] || GW6="${GW6}%${IFACE}"
      fi
    fi
  else
    info "IPv6 not available or timeout - continuing with IPv4 only"
  fi

  DETECTED_DNS="$(awk '/^nameserver/{print $2}' /etc/resolv.conf | paste -sd' ' -)"
  if [[ -z "$DETECTED_DNS" ]]; then
    warn "No DNS servers detected in /etc/resolv.conf"
  else
    info "Detected DNS servers: $DETECTED_DNS"
  fi

  CUR_HOSTNAME="$(hostname)"

  local CONSOLES=("console=tty0")
  if [[ -e /dev/hvc0 ]]; then
    CONSOLES+=("console=hvc0,115200n8")
  elif [[ -e /dev/ttyS0 ]]; then
    CONSOLES+=("console=ttyS0,115200n8")
  fi
  CONSOLE_ARGS="${CONSOLES[*]}"

  EARLY_IPv4=""
  if [[ -n "${IP4_ADDR:-}" && -n "${GW4:-}" && -n "${IP4_MASK:-}" ]]; then
    EARLY_IPv4="ip=${IP4_ADDR}::${GW4}:${IP4_MASK}:${CUR_HOSTNAME}:${IFACE}:off"
  fi

  # Detect NIC driver/module name for inclusion in target initramfs (best-effort)
  local DRIVER_LINK DRIVER_MODULE_PATH DRIVER_NAME MODULE_NAME
  DRIVER_LINK="$(readlink -f "/sys/class/net/${IFACE}/device/driver" 2>/dev/null || true)"
  if [[ -n "${DRIVER_LINK:-}" ]]; then
    DRIVER_NAME="$(basename "$DRIVER_LINK" || true)"
  fi
  DRIVER_MODULE_PATH="$(readlink -f "/sys/class/net/${IFACE}/device/driver/module" 2>/dev/null || true)"
  if [[ -n "${DRIVER_MODULE_PATH:-}" && "$DRIVER_MODULE_PATH" == /sys/module/* ]]; then
    MODULE_NAME="$(basename "$DRIVER_MODULE_PATH" || true)"
  fi
  if [[ -n "${MODULE_NAME:-}" && "$MODULE_NAME" != "module" ]]; then
    NIC_MODULE="$MODULE_NAME"
  elif [[ -n "${DRIVER_NAME:-}" && "$DRIVER_NAME" != "module" ]]; then
    NIC_MODULE="$DRIVER_NAME"
  else
    local UEVENT_FILE
    UEVENT_FILE="/sys/class/net/${IFACE}/device/uevent"
    if [[ -r "$UEVENT_FILE" ]]; then
      NIC_MODULE="$(awk -F= '/^DRIVER=/{print $2}' "$UEVENT_FILE" 2>/dev/null || true)"
    else
      NIC_MODULE=""
    fi
  fi

  echo
  info "Detected:"
  echo "  Disk:           $DISK"
  echo "  Interface:      $IFACE (MAC $MAC, MTU $MTU)"
  echo "  IPv4:           ${IP4_CIDR:-none}  (gw ${GW4:-none})"
  echo "  IPv6:           ${IP6_CIDR:-none}  (gw ${GW6:-none})"
  echo "  DNS detected:   ${DETECTED_DNS:-none}"
  echo "  Hostname:       ${CUR_HOSTNAME}"
  echo "  Consoles:       ${CONSOLE_ARGS}"
  echo
  info "Testing DNS resolution..."
  if nslookup mirrors.tuna.tsinghua.edu.cn >/dev/null 2>&1; then
    info "DNS resolution working: mirrors.tuna.tsinghua.edu.cn resolves"
  else
    warn "DNS resolution may be problematic - installer might need static DNS"
  fi
}

# -----------------------------
# Prepare authorized keys file
# -----------------------------
prepare_authorized_keys() {
  echo
  info "Using LUKS + LVM: ext4 root in LVM volume group vg0 (no swap)"
  echo "$PUBKEY" > "$AUTHKEYS_PATH"
  chmod 0644 "$AUTHKEYS_PATH"
  info "SSH public key written to $AUTHKEYS_PATH"
}

# -----------------------------
# Prepare /boot paths and download netboot
# -----------------------------
prepare_boot_paths() {
  if findmnt /boot >/dev/null 2>&1; then
    KERNEL_LOCAL="/boot/debian-installer-vmlinuz"
    INITRD_LOCAL="/boot/debian-installer-initrd.gz"
    GRUB_KERNEL_PATH="/debian-installer-vmlinuz"
    GRUB_INITRD_PATH="/debian-installer-initrd.gz"
    info "Detected separate /boot partition"
  else
    KERNEL_LOCAL="/boot/debian-installer-vmlinuz"
    INITRD_LOCAL="/boot/debian-installer-initrd.gz"
    GRUB_KERNEL_PATH="/boot/debian-installer-vmlinuz"
    GRUB_INITRD_PATH="/boot/debian-installer-initrd.gz"
    info "Detected /boot as directory on root filesystem"
  fi
  INITRD_ORIGINAL="${INITRD_LOCAL}.original"
}

download_netboot_files() {
  local NETBOOT_BASE
  NETBOOT_BASE="http://mirrors.tuna.tsinghua.edu.cn/debian/dists/bookworm/main/installer-amd64/current/images/netboot/debian-installer/amd64"
  local KERNEL_URL
  local INITRD_URL
  KERNEL_URL="${NETBOOT_BASE}/linux"
  INITRD_URL="${NETBOOT_BASE}/initrd.gz"

  info "Downloading official Debian netboot files..."
  if [[ ! -f "$KERNEL_LOCAL" ]]; then
    info "Downloading kernel from $KERNEL_URL ..."
    curl -fL "$KERNEL_URL" -o "$KERNEL_LOCAL"
    info "Kernel downloaded to $KERNEL_LOCAL"
  else
    info "Kernel already exists: $KERNEL_LOCAL"
  fi
  info "Downloading initrd from $INITRD_URL ..."
  curl -fL "$INITRD_URL" -o "$INITRD_ORIGINAL"
  info "Original initrd downloaded to $INITRD_ORIGINAL"
}

# -----------------------------
# Generate preseed (template + token substitution)
# -----------------------------
generate_preseed() {
  # Parse mirror URL
  local proto rest host path
  proto="$(awk -F '://' '{print $1}' <<<"$MIRROR_URL")"
  rest="$(awk -F '://' '{print $2}' <<<"$MIRROR_URL")"
  host="$(cut -d/ -f1 <<<"$rest")"
  path="/$(cut -d/ -f2- <<<"$rest")"
  [[ "$path" == "/" ]] && path="/debian"

  info "Mirror parsed as: protocol=$proto, host=$host, path=$path"

  local IP6_AUTOCONF="true"
  IP6_ADDR="${IP6_CIDR%/*:-}"
  local IP6_PREFIX
  IP6_PREFIX="${IP6_CIDR#*/}"
  
  # Force /64 for VPS environments that assign /128
  if [[ "$IP6_PREFIX" == "128" ]]; then
    info "Converting IPv6 prefix from /128 to /64 for proper routing"
    IP6_PREFIX="64"
  fi
  
  if [[ -n "${IP6_ADDR:-}" && -n "${IP6_PREFIX:-}" ]]; then
    IP6_AUTOCONF="false"
  fi

  # Build static early IP string using dotted netmask, new hostname, and classic eth0
  local KERNEL_IP_STATIC=""
  if [[ -n "${IP4_ADDR:-}" && -n "${GW4:-}" && -n "${IP4_MASK:-}" ]]; then
    KERNEL_IP_STATIC="ip=${IP4_ADDR}::${GW4}:${IP4_MASK}:${NEW_HOSTNAME}:eth0:off"
  fi

  cat > "$PRESEED_PATH" <<'EOF_PRESEED'
### Locale & keyboard
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
d-i console-setup/ask_detect boolean false

### Networking
d-i netcfg/choose_interface select auto
d-i netcfg/dhcp_timeout string 10
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string __IPV4_ADDR__
d-i netcfg/get_netmask string __IPV4_MASK__
d-i netcfg/get_gateway string __IPV4_GW__
d-i netcfg/get_nameservers string __DNS__
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string __HOSTNAME__
d-i netcfg/get_domain string
d-i hw-detect/load_firmware boolean false

### Load required modules
d-i anna/choose_modules string \
  network-console cdebconf-text-udeb ca-certificates-udeb \
  partman-base partman-basicfilesystems partman-ext3 \
  partman-auto partman-auto-lvm partman-auto-crypto \
  partman-crypto partman-crypto-dm crypto-dm-modules \
  partman-lvm lvm2-udeb \
  crypto-modules dm-crypt-module

### Mirrors
d-i mirror/country string manual
d-i mirror/protocol string __MIRROR_PROTO__
d-i mirror/http/hostname string __MIRROR_HOST__
d-i mirror/http/directory string __MIRROR_PATH__
d-i mirror/http/proxy string
d-i mirror/suite string bookworm

### Partitioning
# Disk selection
d-i partman-auto/disk string __DISK__

# Enable encryption
d-i partman-auto/method string crypto
d-i partman-crypto/passphrase password __LUKS_PASSPHRASE__
d-i partman-crypto/passphrase-again password __LUKS_PASSPHRASE__
d-i partman-crypto/weak_passphrase boolean true

# BIOS-only: treat system as non-EFI and force GPT label
d-i partman-efi/non_efi_system boolean true
d-i partman-partitioning/choose_label select gpt
d-i partman-partitioning/default_label string gpt

d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-md/confirm boolean true
d-i partman-auto-crypto/erase_disks boolean false
d-i partman/default_filesystem string ext4
d-i partman-auto-lvm/new_vg_name string vg0
d-i partman-auto-lvm/guided_size string max
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-auto/choose_recipe select atomic

# Mount by UUID for stability
d-i partman/mount_style select uuid

### Base system
tasksel tasksel/first multiselect standard
d-i pkgsel/include string openssh-server chrony dropbear-initramfs ca-certificates cryptsetup cryptsetup-initramfs lvm2
d-i pkgsel/upgrade select none
popularity-contest popularity-contest/participate boolean false

### Users
d-i passwd/root-login boolean true
d-i passwd/root-password-crypted password __ROOT_PASSWORD_HASH__
d-i passwd/make-user boolean false

### Bootloader
d-i grub-installer/only_debian boolean true
d-i grub-installer/bootdev string __DISK__

### Finish
d-i finish-install/reboot_in_progress note

### Network console
d-i network-console/password password __INSTALLER_PASSWORD__
d-i network-console/password-again password __INSTALLER_PASSWORD__

### Late command
d-i preseed/late_command string /bin/sh /late.sh "__PUBKEY_B64__" "__DROPBEAR_PORT__" "__IP_KERNEL_STATIC__" "eth0" "__IPV6_ADDR__" "__IPV6_PREFIX__" "__IPV6_GW__" "__HOSTNAME__" "__DISK__" "__NIC_MODULE__" "__IPV4_ADDR__" "__IPV4_MASK__" "__IPV4_GW__" "__DNS__"
EOF_PRESEED

  # Substitute tokens
  # Prepare base64-encoded public key for safe substitution
  local PUBKEY_B64
  PUBKEY_B64="$(printf '%s' "$PUBKEY" | base64 | tr -d '\n')"

  sed -i \
    -e "s|__DISK__|$DISK|g" \
    -e "s|__IFACE__|$IFACE|g" \
    -e "s|__MAC__|$MAC|g" \
    -e "s|__HOSTNAME__|$NEW_HOSTNAME|g" \
    -e "s|__MIRROR_PROTO__|$proto|g" \
    -e "s|__MIRROR_HOST__|$host|g" \
    -e "s|__MIRROR_PATH__|$path|g" \
    -e "s|__DROPBEAR_PORT__|$DROPBEAR_PORT|g" \
    -e "s|__INSTALLER_PASSWORD__|$INSTALLER_PASSWORD|g" \
    -e "s|__ROOT_PASSWORD_HASH__|$ROOT_PASSWORD_HASH|g" \
    -e "s|__IPV4_ADDR__|${IP4_ADDR:-}|g" \
    -e "s|__IPV4_MASK__|${IP4_MASK:-}|g" \
    -e "s|__IPV4_GW__|${GW4:-}|g" \
    -e "s|__DNS__|$DNS|g" \
    -e "s|__LUKS_PASSPHRASE__|$LUKS_PASSPHRASE|g" \
    -e "s|__PUBKEY_B64__|$PUBKEY_B64|g" \
    -e "s|__IP_KERNEL_STATIC__|$KERNEL_IP_STATIC|g" \
    -e "s|__NIC_MODULE__|$NIC_MODULE|g" \
    -e "s|__IPV6_ADDR__|${IP6_ADDR:-}|g" \
    -e "s|__IPV6_PREFIX__|${IP6_PREFIX:-}|g" \
    -e "s|__IPV6_GW__|${GW6:-}|g" \
    "$PRESEED_PATH"

  info "Preseed generation completed successfully"
}

# -----------------------------
# Embed preseed into initrd
# -----------------------------
embed_preseed() {
  info "Embedding the finalized preseed into initrd..."
  local TEMP_DIR="/tmp/initrd-preseed-$$"
  local INITRD_WORK="/tmp/initrd-work-$$"
  mkdir -p "$TEMP_DIR" "$INITRD_WORK"

  cp "$PRESEED_PATH" "$TEMP_DIR/preseed.cfg"
  # Create helper script to be executed by late_command
  cat > "$TEMP_DIR/late.sh" <<'EOF_LATE'
#!/bin/sh
set -eu

PUBKEY_B64="$1"
DROPBEAR_PORT="$2"
IP_KERNEL="$3"
IFACE="$4"
IPV6_ADDR="$5"
IPV6_PREFIX="$6"
IPV6_GW="$7"
HOSTNAME_TGT="$8"
DISK_DEVICE="$9"
NIC_MODULE="${10:-}"
IPV4_ADDR_TGT="${11:-}"
IPV4_MASK_TGT="${12:-}"
IPV4_GW_TGT="${13:-}"
DNS_TGT="${14:-}"

in-target /usr/bin/hostnamectl set-hostname "$HOSTNAME_TGT" || true

mkdir -p /target/root/.ssh /target/etc/dropbear-initramfs /target/etc/dropbear/initramfs
printf '%s' "$PUBKEY_B64" | base64 -d > /target/root/.ssh/authorized_keys
printf '\n' >> /target/root/.ssh/authorized_keys
printf '%s' "$PUBKEY_B64" | base64 -d > /target/etc/dropbear-initramfs/authorized_keys
printf '\n' >> /target/etc/dropbear-initramfs/authorized_keys
printf '%s' "$PUBKEY_B64" | base64 -d > /target/etc/dropbear/initramfs/authorized_keys
printf '\n' >> /target/etc/dropbear/initramfs/authorized_keys
chmod 600 /target/root/.ssh/authorized_keys /target/etc/dropbear-initramfs/authorized_keys /target/etc/dropbear/initramfs/authorized_keys

cat > /target/etc/dropbear-initramfs/config <<EOF_DB
DROPBEAR_OPTIONS="-p $DROPBEAR_PORT -s -j -k -I 600"
EOF_DB
cat > /target/etc/dropbear/initramfs/dropbear.conf <<EOF_DB2
DROPBEAR_OPTIONS="-p $DROPBEAR_PORT -s -j -k -I 600"
EOF_DB2

# Ensure early networking via GRUB cmdline using a grub.d override file (avoids sed quoting issues)
mkdir -p /target/etc/default/grub.d
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet %s net.ifnames=0 biosdevname=0"\n' "$IP_KERNEL" > /target/etc/default/grub.d/80-installer-ip.cfg

# Also set initramfs early networking config
IP_ONLY="${IP_KERNEL#ip=}"
# If CIDR is present in the address field (before first ':'), strip it; keep existing mask field intact
ADDR_FIELD="${IP_ONLY%%:*}"
REST="${IP_ONLY#${ADDR_FIELD}}"  # includes leading ':'s
ADDR_NO_CIDR="${ADDR_FIELD%/*}"
IP_ONLY="${ADDR_NO_CIDR}${REST}"
if grep -q '^IP=' /target/etc/initramfs-tools/initramfs.conf 2>/dev/null; then
  sed -i "s/^IP=.*/IP=\"$IP_ONLY\"/" /target/etc/initramfs-tools/initramfs.conf || true
else
  printf 'IP="%s"\n' "$IP_ONLY" >> /target/etc/initramfs-tools/initramfs.conf
fi

# Ensure required modules are included in initramfs
Fallbacks="virtio_net e1000e igb ixgbe vmxnet3"
for m in dm_mod dm_crypt aes xts lvm dm_snapshot dm_mirror lvm2 cryptsetup $NIC_MODULE $Fallbacks; do
  [ -n "$m" ] && [ "$m" != "module" ] && echo "$m" >> /target/etc/initramfs-tools/modules
done

# Configure IPv4 on the installed system (runtime) using allow-hotplug only to avoid double bring-up
# Clean up main interfaces file to prevent conflicts
cat > /target/etc/network/interfaces <<EOF_MAIN_IF
# This file describes the network interfaces available on your system
# and how to activate them. For more information, see interfaces(5).

source /etc/network/interfaces.d/*

# The loopback network interface
auto lo
iface lo inet loopback
EOF_MAIN_IF

# Now create the eth0 configuration
mkdir -p /target/etc/network/interfaces.d
cat > /target/etc/network/interfaces.d/eth0 <<EOF_IFV4
allow-hotplug eth0
iface eth0 inet static
  address $IPV4_ADDR_TGT
  netmask $IPV4_MASK_TGT
  gateway $IPV4_GW_TGT
  dns-nameservers $DNS_TGT
EOF_IFV4
grep -q '^source-directory /etc/network/interfaces.d' /target/etc/network/interfaces || \
  echo 'source-directory /etc/network/interfaces.d' >> /target/etc/network/interfaces

# Configure IPv6 on the installed system (runtime) after IPv4 file is written
if [ -n "$IPV6_ADDR" ] && [ "$IPV6_ADDR" != ":0" ] && [ "$IPV6_ADDR" != "0" ]; then
  # Normalize link-local gateway to eth0
  GW6_NORM="$IPV6_GW"
  case "$GW6_NORM" in
    fe80:*%*) GW6_NORM="${GW6_NORM%%%*}%eth0" ;;
    fe80:*) GW6_NORM="${GW6_NORM}%eth0" ;;
  esac
  
  # Fix IPv6 prefix - force /64 if /128 is detected (common in VPS environments)
  V6_PREFIX="$IPV6_PREFIX"
  if [ "$V6_PREFIX" = "128" ]; then
    V6_PREFIX="64"
    echo "Note: Converting /128 to /64 for proper IPv6 subnet configuration" >> /target/root/install.log
  fi
  
  # Remove any CIDR notation from address
  V6_ADDR_NO_CIDR="${IPV6_ADDR%/*}"
  
  # Remove %interface from gateway for config file
  GW6_CONFIG="${GW6_NORM%%%*}"
  
  {
    echo
    echo "iface eth0 inet6 static"
    echo "  address $V6_ADDR_NO_CIDR"
    echo "  netmask $V6_PREFIX"
    if [ -n "$GW6_CONFIG" ]; then
      echo "  gateway $GW6_CONFIG"
      echo "  accept_ra 0"
      # Use the full gateway with interface for the route command
      echo "  post-up ip -6 route replace default via $GW6_NORM dev eth0 || true"
    fi
    echo "  pre-down ip -6 route del default || true"
  } >> /target/etc/network/interfaces.d/eth0
  
  # Log the configuration for debugging
  {
    echo "IPv6 Configuration:"
    echo "  Address: $V6_ADDR_NO_CIDR"
    echo "  Prefix: $V6_PREFIX"
    echo "  Gateway: $GW6_CONFIG (normalized: $GW6_NORM)"
  } >> /target/root/install.log
else
  echo "iface eth0 inet6 auto" >> /target/etc/network/interfaces.d/eth0
fi

# Ensure initramfs dropbear tears down networking before pivot
sed -i 's/^#\?IFDOWN=.*/IFDOWN='"'"'*'"'"'/' /target/etc/dropbear/initramfs/dropbear.conf || \
  echo "IFDOWN='*'" >> /target/etc/dropbear/initramfs/dropbear.conf

in-target update-initramfs -u || true
in-target grub-install "$DISK_DEVICE" || true
in-target update-grub || true

exit 0
EOF_LATE
  chmod 0755 "$TEMP_DIR/late.sh"

  info "Preseed size: $(wc -l < "$PRESEED_PATH") lines"
  (
    cd "$INITRD_WORK"
    gzip -cd "$INITRD_ORIGINAL" | cpio -idm
    cp "$PRESEED_PATH" preseed.cfg
    cp "$TEMP_DIR/late.sh" late.sh
    chmod 0644 preseed.cfg
    chmod 0755 late.sh
    find . | cpio -H newc -o | gzip -c > "$INITRD_LOCAL"
  )
  rm -rf "$INITRD_WORK" "$TEMP_DIR"
  rm -f "$INITRD_ORIGINAL"

  info "Initrd successfully repacked with embedded preseed and authorized keys"
}

# -----------------------------
# Configure GRUB entry and defaults
# -----------------------------
configure_grub() {
  local BOOT_PART
  BOOT_PART="$(findmnt -no SOURCE /boot 2>/dev/null || echo "$ROOT_SRC")"
  if [[ -z "$BOOT_PART" ]]; then
    error "Could not detect boot partition"
    exit 1
  fi
  local BOOT_PART_NUM
  if [[ "$BOOT_PART" =~ [0-9]+$ ]]; then
    BOOT_PART_NUM="${BOOT_PART##*[^0-9]}"
  else
    error "Could not extract partition number from $BOOT_PART"
    exit 1
  fi
  local GRUB_BOOT_DEV="(hd0,${BOOT_PART_NUM})"

  info "Detected boot partition: $BOOT_PART"
  info "Using GRUB device: $GRUB_BOOT_DEV"

  cat >/etc/grub.d/40_debian_installer <<EOF_GRUB
#!/bin/sh
set -e
cat <<GRUB_EOF
menuentry '$GRUB_LABEL' {
    insmod part_gpt
    insmod part_msdos
    insmod linux

    set root='$GRUB_BOOT_DEV'

    echo "Loading Debian installer via netboot (direct kernel boot) ..."
    echo "Boot device: $GRUB_BOOT_DEV"

    if [ ! -f ${GRUB_KERNEL_PATH} ]; then
        echo "Error: Kernel file not found at ${GRUB_KERNEL_PATH}"
        sleep 5
        return
    fi
    if [ ! -f ${GRUB_INITRD_PATH} ]; then
        echo "Error: Initrd file not found at ${GRUB_INITRD_PATH}"
        sleep 5
        return
    fi

    echo "Files verified, loading kernel..."
    echo "Console: tty0 (simplified for TUI visibility)"

    linux ${GRUB_KERNEL_PATH} auto=true priority=critical vga=normal nomodeset nofb video=off \
      modprobe.blacklist=cirrus,bochs_drm,qxl,drm,drm_kms_helper,vga16fb,vesafb,vfb,uvesafb \
      console=tty0 ipv6.disable=0 preseed/file=/preseed.cfg preseed/initrd=true \
      preseed/locale=en_US.UTF-8 DEBIAN_FRONTEND=text netcfg/dhcp_timeout=10 \
      netcfg/choose_interface=auto netcfg/disable_dhcp=true dropbear_rsa_fingerprint_prompt=no net.ifnames=0 biosdevname=0
    initrd ${GRUB_INITRD_PATH}
}
GRUB_EOF
EOF_GRUB
  chmod +x /etc/grub.d/40_debian_installer
  
  # Ensure crypto and LVM modules are loaded
  echo "dm_mod" >> /etc/initramfs-tools/modules
  echo "dm_crypt" >> /etc/initramfs-tools/modules
  echo "aes" >> /etc/initramfs-tools/modules
  echo "xts" >> /etc/initramfs-tools/modules
  update-initramfs -u || true
  
  update-grub

  info "Configuring GRUB for installer boot..."
  
  # Update GRUB settings
  if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
    sed -i 's/^GRUB_DEFAULT.*/GRUB_DEFAULT=saved/' /etc/default/grub
  else
    echo "GRUB_DEFAULT=saved" >> /etc/default/grub
  fi
  
  if grep -q '^GRUB_TIMEOUT=' /etc/default/grub; then
    sed -i 's/^GRUB_TIMEOUT.*/GRUB_TIMEOUT=10/' /etc/default/grub
  else
    echo "GRUB_TIMEOUT=10" >> /etc/default/grub
  fi
  
  if ! grep -q '^GRUB_SAVEDEFAULT=' /etc/default/grub; then
    echo "GRUB_SAVEDEFAULT=true" >> /etc/default/grub
  fi
  
  update-grub

  echo
  info "Created GRUB entry: $GRUB_LABEL"
  echo "Kernel:  $KERNEL_LOCAL (GRUB path: $GRUB_KERNEL_PATH)"
  echo "Initrd:  $INITRD_LOCAL (GRUB path: $GRUB_INITRD_PATH) - WITH EMBEDDED PRESEED"
  echo "Preseed: Embedded in initrd as /preseed.cfg ($(wc -l < "$PRESEED_PATH") lines)"
  echo "Mirror:  $MIRROR_URL"
  echo "DNS:     ${DNS:-$DNS_DEFAULT}"
  echo "Layout:  LUKS container → LVM volume group 'vg0' → logical volume 'root' (ext4)"
}

set_one_time_boot() {
  info "Setting one-time boot to: $GRUB_LABEL"
  
  # Verify GRUB menu entry exists before setting boot target
  if ! grep -q "$GRUB_LABEL" /boot/grub/grub.cfg; then
    error "GRUB menu entry '$GRUB_LABEL' not found in grub.cfg"
    error "Cannot set one-time boot. Check GRUB configuration."
    return 1
  fi
  
  # Set one-time boot with verification
  if grub-reboot "$GRUB_LABEL"; then
    if grub-editenv list | grep -q "next_entry"; then
      info "✓ One-time boot target set successfully"
      local next_entry=$(grub-editenv list | grep next_entry)
      info "Boot target: $next_entry"
    else
      warn "grub-reboot command succeeded but next_entry not found"
      warn "You may need to manually select '$GRUB_LABEL' from GRUB menu"
    fi
  else
    error "grub-reboot command failed"
    error "You will need to manually select '$GRUB_LABEL' from GRUB menu"
    return 1
  fi
}



print_ready_note() {
  cat <<EONOTE

===============================================================
Debian 12 Installer Ready

To proceed: reboot
===============================================================
EONOTE
}

# -----------------------------
# Main
# -----------------------------
main() {
  echo
  echo "========================================"
  echo "Debian 12 LUKS+LVM Installer (BIOS)"
  echo "========================================"
  echo

  check_requirements
  load_config
  validate_config
  display_config_summary
  
  cleanup_previous
  detect_system
  prepare_authorized_keys
  prepare_boot_paths
  download_netboot_files
  generate_preseed
  embed_preseed
  configure_grub
  set_one_time_boot || {
    warn "One-time boot setup failed, but installer is ready"
    warn "Manually select '$GRUB_LABEL' from GRUB menu after reboot"
  }
  print_ready_note
}

main "$@"
