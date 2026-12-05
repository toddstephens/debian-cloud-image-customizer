#!/usr/bin/env bash
if [ -z "${BASH_VERSION:-}" ]; then
  exec /bin/bash "$0" "$@"
fi
set -euo pipefail

BASE_IMAGE=""
OVERLAY_IMAGE=""
DISK_SIZE=""
RESIZE_PART=""
SIZE_MODE_SET=0
FIRMWARE_MODE=""
GUEST_HOSTNAME=""
ADMIN_USER=""
ADMIN_UID=""
NET_MODE=""
IFACE=""
STATIC_IP=""
GATEWAY=""
DNS_INPUT=""
DISABLE_IPV6=""
PACKAGES_INPUT=""
PACKAGE_FILE=""
PKG_MODE_SET=0
DEBUG_MODE="no"

declare -a SSH_KEY_SOURCE_FILES=()
declare -a SSH_PUBKEY_ARGS=()
SSH_MODE_SET=0
ROOT_SSH_KEY=""
REGEN_HOST_KEYS="yes"

BOOT_VM=""
VM_NAME=""
VM_MEMORY=""
VM_VCPUS=""
LIBVIRT_NET=""
OS_VARIANT=""
LIBVIRT_URI="qemu:///system"

usage() {
  cat <<'EOF'
Usage: create-overlay-image.sh [OPTIONS]

Image, Disk Resize & User Options:
  -b, --base FILE             Path to base/template QCOW2 image
  -o, --overlay FILE          Path for new overlay QCOW2 image
  -s, --size SIZE             Resize overlay disk and root filesystem (e.g., 20G, 50G, +15G)
      --resize-part NUM       Partition number to expand (default: auto-detect last on disk)
      --no-resize             Keep base template disk size without prompting
  -H, --hostname FQDN         Guest hostname or FQDN (e.g., web01 or web01.home.arpa)
  -u, --user USERNAME         Administrator username to create/update
      --uid UID               Optional numeric UID for the administrator user

SSH Key & Host-Key Options:
  -k, --ssh-key FILE          SSH public key file (.pub or authorized_keys; repeatable)
      --ssh-pubkey KEY        Literal SSH public key string (repeatable)
      --root-ssh-key          Also inject provided SSH public key(s) into 'root'
      --no-ssh-key            Skip SSH public key injection without prompting
      --regen-host-keys       Regenerate unique SSH host keys in /etc/ssh (default)
      --no-regen-host-keys    Keep existing SSH host keys from the base image

Guest Networking & Package Options:
  -n, --net MODE              Networking mode: dhcp or static
      --dhcp                  Shorthand for --net dhcp
      --static                Shorthand for --net static
  -i, --iface NAME            Guest NIC name (default: auto-match primary Ethernet NIC)
      --ip CIDR               Static IPv4 address with prefix (e.g., 192.168.122.50/24)
      --gw IP                 Default IPv4 gateway (e.g., 192.168.122.1)
      --dns LIST              Comma- or space-separated DNS servers (default: 1.1.1.1,8.8.8.8)
  -6, --disable-ipv6          Disable IPv6 in network config and sysctl
      --enable-ipv6           Keep IPv6 enabled (skips interactive IPv6 prompt)
  -p, --packages LIST         Comma- or space-separated package names to install
  -f, --package-file FILE     File containing package names to install (one per line)
      --no-packages           Skip package installation without prompting

Libvirt Registration & Boot Options (virt-install):
      --boot                  Register and boot the new VM in libvirt after customization
      --no-boot               Build the overlay image only (skip virt-install prompt)
  -B, --firmware MODE         VM boot firmware: bios or uefi
      --bios                  Shorthand for --firmware bios
      --uefi                  Shorthand for --firmware uefi
      --vm-name NAME          Libvirt VM name (default: short guest hostname)
      --memory MB             VM RAM in MiB (default: 2048)
      --vcpus COUNT           Virtual CPU count (default: 2)
      --libvirt-net SPEC      Libvirt network (default: 'network=default', or e.g. 'bridge=br0')
      --os-variant NAME       OS variant for virt-install (default: auto-detect debian13)
      --connect URI           Libvirt connection URI (default: qemu:///system)

Diagnostics:
  -d, --debug                 Enable verbose virt-customize output (-v) and guest sh trace
  -h, --help                  Show this help message
EOF
}

require_arg() {
  if [[ $# -lt 2 || -z "${2:-}" ]]; then
    echo "Error: Option '$1' requires an argument." >&2
    exit 1
  fi
}

# POSIX-safe single-quoting helper for generating /bin/sh guest scripts
sh_quote() {
  local val="${1:-}"
  printf "'%s'" "${val//\'/\'\\\'\'}"
}

set_net_mode() {
  local requested="${1,,}"
  requested="${requested//[^a-z]/}"
  if [[ -n "$NET_MODE" && "$NET_MODE" != "$requested" ]]; then
    echo "Error: Conflicting networking options ('${NET_MODE}' vs '${requested}')." >&2
    exit 1
  fi
  NET_MODE="$requested"
}

detect_default_ssh_key() {
  local target_home="$HOME"
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    local sudo_home
    sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)"
    [[ -n "$sudo_home" ]] && target_home="$sudo_home"
  fi
  local candidate
  for candidate in \
    "${target_home}/.ssh/id_ed25519.pub" \
    "${target_home}/.ssh/id_ecdsa.pub" \
    "${target_home}/.ssh/id_rsa.pub"; do
    if [[ -f "$candidate" && -r "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

host_has_uefi_firmware() {
  if compgen -G "/usr/share/qemu/firmware/*.json" >/dev/null &&
    grep -ql '"uefi"' /usr/share/qemu/firmware/*.json 2>/dev/null; then
    return 0
  fi
  local fw_dir
  for fw_dir in /usr/share/OVMF /usr/share/ovmf /usr/share/AAVMF /usr/share/qemu-efi-aarch64; do
    if [[ -d "$fw_dir" ]] && compgen -G "${fw_dir}/*.fd" >/dev/null; then
      return 0
    fi
  done
  return 1
}

# Parse command-line options
while [[ $# -gt 0 ]]; do
  case "$1" in
  -b | --base)
    require_arg "$@"
    BASE_IMAGE="$2"
    shift 2
    ;;
  -o | --overlay)
    require_arg "$@"
    OVERLAY_IMAGE="$2"
    shift 2
    ;;
  -s | --size)
    require_arg "$@"
    DISK_SIZE="$2"
    SIZE_MODE_SET=1
    shift 2
    ;;
  --resize-part)
    require_arg "$@"
    RESIZE_PART="$2"
    shift 2
    ;;
  --no-resize)
    SIZE_MODE_SET=1
    shift
    ;;
  -H | --hostname)
    require_arg "$@"
    GUEST_HOSTNAME="$2"
    shift 2
    ;;
  -u | --user)
    require_arg "$@"
    ADMIN_USER="$2"
    shift 2
    ;;
  --uid)
    require_arg "$@"
    ADMIN_UID="$2"
    shift 2
    ;;
  -k | --ssh-key)
    require_arg "$@"
    SSH_KEY_SOURCE_FILES+=("$2")
    SSH_MODE_SET=1
    shift 2
    ;;
  --ssh-pubkey)
    require_arg "$@"
    SSH_PUBKEY_ARGS+=("$2")
    SSH_MODE_SET=1
    shift 2
    ;;
  --root-ssh-key)
    ROOT_SSH_KEY="yes"
    shift
    ;;
  --no-ssh-key)
    SSH_MODE_SET=1
    shift
    ;;
  --regen-host-keys)
    REGEN_HOST_KEYS="yes"
    shift
    ;;
  --no-regen-host-keys)
    REGEN_HOST_KEYS="no"
    shift
    ;;
  -n | --net)
    require_arg "$@"
    set_net_mode "$2"
    shift 2
    ;;
  --dhcp)
    set_net_mode "dhcp"
    shift
    ;;
  --static)
    set_net_mode "static"
    shift
    ;;
  -i | --iface)
    require_arg "$@"
    IFACE="$2"
    shift 2
    ;;
  --ip)
    require_arg "$@"
    STATIC_IP="$2"
    shift 2
    ;;
  --gw)
    require_arg "$@"
    GATEWAY="$2"
    shift 2
    ;;
  --dns)
    require_arg "$@"
    DNS_INPUT="$2"
    shift 2
    ;;
  -6 | --disable-ipv6)
    DISABLE_IPV6="yes"
    shift
    ;;
  --enable-ipv6)
    DISABLE_IPV6="no"
    shift
    ;;
  -p | --packages)
    require_arg "$@"
    PACKAGES_INPUT="${PACKAGES_INPUT:+$PACKAGES_INPUT }$2"
    PKG_MODE_SET=1
    shift 2
    ;;
  -f | --package-file)
    require_arg "$@"
    PACKAGE_FILE="$2"
    PKG_MODE_SET=1
    shift 2
    ;;
  --no-packages)
    PKG_MODE_SET=1
    shift
    ;;
  --boot)
    BOOT_VM="yes"
    shift
    ;;
  --no-boot)
    BOOT_VM="no"
    shift
    ;;
  -B | --firmware)
    require_arg "$@"
    FIRMWARE_MODE="${2,,}"
    shift 2
    ;;
  --bios)
    FIRMWARE_MODE="bios"
    shift
    ;;
  --uefi)
    FIRMWARE_MODE="uefi"
    shift
    ;;
  --vm-name)
    require_arg "$@"
    VM_NAME="$2"
    shift 2
    ;;
  --memory)
    require_arg "$@"
    VM_MEMORY="$2"
    shift 2
    ;;
  --vcpus)
    require_arg "$@"
    VM_VCPUS="$2"
    shift 2
    ;;
  --libvirt-net)
    require_arg "$@"
    LIBVIRT_NET="$2"
    shift 2
    ;;
  --os-variant)
    require_arg "$@"
    OS_VARIANT="$2"
    shift 2
    ;;
  --connect)
    require_arg "$@"
    LIBVIRT_URI="$2"
    shift 2
    ;;
  -d | --debug)
    DEBUG_MODE="yes"
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "Error: Unknown option '$1'" >&2
    usage
    exit 1
    ;;
  esac
done

# Verify baseline host tools
for cmd in qemu-img virt-customize realpath; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' is not installed." >&2
    exit 1
  fi
done

# Interactive prompts for omitted parameters
[[ -z "$BASE_IMAGE" ]] && read -r -p "Base template QCOW2 path: " BASE_IMAGE
[[ -z "$OVERLAY_IMAGE" ]] && read -r -p "New overlay QCOW2 path: " OVERLAY_IMAGE

if [[ "$SIZE_MODE_SET" -eq 0 ]]; then
  read -r -p "Target disk size (e.g., 20G or +10G, press Enter to keep template size): " DISK_SIZE
  DISK_SIZE="${DISK_SIZE//[[:space:]]/}"
fi

if [[ -z "$GUEST_HOSTNAME" ]]; then
  default_host="$(basename "${OVERLAY_IMAGE:-debian-vm}")"
  default_host="${default_host%.*}"
  default_host="$(printf '%s' "$default_host" | tr '[:upper:]_' '[:lower:]-' | sed 's/[^a-z0-9.-]//g; s/^[.-]*//; s/[.-]*$//')"
  default_host="${default_host:-debian-vm}"
  read -r -p "Guest hostname (default: ${default_host}): " GUEST_HOSTNAME
  GUEST_HOSTNAME="${GUEST_HOSTNAME:-$default_host}"
fi
GUEST_HOSTNAME="${GUEST_HOSTNAME,,}"

[[ -z "$ADMIN_USER" ]] && read -r -p "Administrator username: " ADMIN_USER

# Interactive prompt for SSH public key injection
if [[ "$SSH_MODE_SET" -eq 0 ]]; then
  default_pub="$(detect_default_ssh_key || true)"
  while true; do
    read -r -p "Inject SSH public key(s) for '${ADMIN_USER}'? [none/file/paste] (default: none): " ssh_choice
    ssh_choice="${ssh_choice,,}"
    ssh_choice="${ssh_choice:-none}"
    case "$ssh_choice" in
    none | n)
      break
      ;;
    file | f)
      if [[ -n "$default_pub" ]]; then
        read -r -p "Path to SSH public key file (default: ${default_pub}): " key_path
        key_path="${key_path:-$default_pub}"
      else
        read -r -p "Path to SSH public key file: " key_path
      fi
      if [[ -z "$key_path" ]]; then
        echo "Error: SSH key file path cannot be empty." >&2
        continue
      fi
      SSH_KEY_SOURCE_FILES+=("$key_path")
      break
      ;;
    paste | p)
      read -r -p "Paste SSH public key line: " pasted_key
      if [[ -z "${pasted_key//[[:space:]]/}" ]]; then
        echo "Error: Pasted SSH public key cannot be empty." >&2
        continue
      fi
      SSH_PUBKEY_ARGS+=("$pasted_key")
      break
      ;;
    *)
      echo "Error: Please enter 'none', 'file', or 'paste'." >&2
      ;;
    esac
  done

  if [[ ("${#SSH_KEY_SOURCE_FILES[@]}" -gt 0 || "${#SSH_PUBKEY_ARGS[@]}" -gt 0) && -z "$ROOT_SSH_KEY" ]]; then
    read -r -p "Also inject SSH public key(s) into 'root'? [y/N]: " root_key_ans
    case "${root_key_ans,,}" in
    y | yes) ROOT_SSH_KEY="yes" ;;
    *) ROOT_SSH_KEY="no" ;;
    esac
  fi
fi
ROOT_SSH_KEY="${ROOT_SSH_KEY:-no}"

if [[ -z "$NET_MODE" ]]; then
  read -r -p "Networking mode [dhcp/static] (default: dhcp): " NET_MODE
  NET_MODE="${NET_MODE,,}"
  NET_MODE="${NET_MODE//[^a-z]/}"
  NET_MODE="${NET_MODE:-dhcp}"
fi

if [[ "$NET_MODE" != "dhcp" && "$NET_MODE" != "static" ]]; then
  echo "Error: Networking mode must be 'dhcp' or 'static' (got '$NET_MODE')." >&2
  exit 1
fi

if [[ "$NET_MODE" == "dhcp" && (-n "$STATIC_IP" || -n "$GATEWAY") ]]; then
  echo "Error: Static --ip/--gw options cannot be combined with DHCP networking mode." >&2
  exit 1
fi

if [[ "$NET_MODE" == "static" ]]; then
  [[ -z "$STATIC_IP" ]] && read -r -p "Static IPv4 in CIDR format (e.g., 192.168.122.50/24): " STATIC_IP
  [[ -z "$GATEWAY" ]] && read -r -p "Default IPv4 gateway (e.g., 192.168.122.1): " GATEWAY
  [[ -z "$DNS_INPUT" ]] && read -r -p "DNS servers (default: 1.1.1.1,8.8.8.8): " DNS_INPUT
  DNS_INPUT="${DNS_INPUT:-1.1.1.1,8.8.8.8}"

  STATIC_IP="${STATIC_IP//[[:space:]]/}"
  GATEWAY="${GATEWAY//[[:space:]]/}"

  if [[ "$STATIC_IP" != */* ]]; then
    echo "Error: Static IP must include CIDR prefix length (for example, /24)." >&2
    exit 1
  fi
  if [[ -z "$GATEWAY" ]]; then
    echo "Error: Gateway is required for static networking." >&2
    exit 1
  fi
fi

if [[ -z "$DISABLE_IPV6" ]]; then
  read -r -p "Disable IPv6? [y/N]: " ipv6_ans
  case "${ipv6_ans,,}" in
  y | yes) DISABLE_IPV6="yes" ;;
  *) DISABLE_IPV6="no" ;;
  esac
fi

if [[ "$PKG_MODE_SET" -eq 0 ]]; then
  while true; do
    read -r -p "Install additional packages? [none/manual/file] (default: none): " pkg_choice
    pkg_choice="${pkg_choice,,}"
    pkg_choice="${pkg_choice:-none}"
    case "$pkg_choice" in
    none | n)
      break
      ;;
    manual | m)
      read -r -p "Enter package names (comma- or space-separated): " PACKAGES_INPUT
      if [[ -z "${PACKAGES_INPUT//[[:space:],]/}" ]]; then
        echo "Error: Enter at least one package name, or choose 'none'." >&2
        continue
      fi
      break
      ;;
    file | f)
      read -r -p "Path to package file (one package per line): " PACKAGE_FILE
      if [[ -z "$PACKAGE_FILE" ]]; then
        echo "Error: Package file path cannot be empty." >&2
        continue
      fi
      break
      ;;
    *)
      echo "Error: Please enter 'none', 'manual', or 'file'." >&2
      ;;
    esac
  done
fi

SHORT_HOST="${GUEST_HOSTNAME%%.*}"

# Interactive prompt for optional virt-install registration, firmware, and resources
if [[ -z "$BOOT_VM" ]]; then
  read -r -p "Register and boot new VM in libvirt now? [y/N]: " boot_ans
  case "${boot_ans,,}" in
  y | yes)
    BOOT_VM="yes"
    if [[ -z "$FIRMWARE_MODE" ]]; then
      read -r -p "Boot firmware mode [bios/uefi] (default: bios): " FIRMWARE_MODE
      FIRMWARE_MODE="${FIRMWARE_MODE,,}"
      FIRMWARE_MODE="${FIRMWARE_MODE:-bios}"
    fi
    if [[ -z "$VM_NAME" ]]; then
      read -r -p "Libvirt VM name (default: ${SHORT_HOST}): " VM_NAME
    fi
    if [[ -z "$VM_MEMORY" ]]; then
      read -r -p "VM memory in MiB (default: 2048): " VM_MEMORY
    fi
    if [[ -z "$VM_VCPUS" ]]; then
      read -r -p "VM vCPUs (default: 2): " VM_VCPUS
    fi
    if [[ -z "$LIBVIRT_NET" ]]; then
      read -r -p "Libvirt network (default: network=default): " LIBVIRT_NET
    fi
    ;;
  *)
    BOOT_VM="no"
    ;;
  esac
elif [[ "$BOOT_VM" == "yes" && -z "$FIRMWARE_MODE" ]]; then
  read -r -p "Boot firmware mode [bios/uefi] (default: bios): " FIRMWARE_MODE
  FIRMWARE_MODE="${FIRMWARE_MODE,,}"
  FIRMWARE_MODE="${FIRMWARE_MODE:-bios}"
fi

# Validate paths, sizes, firmware, hostname, user, and libvirt parameters before password prompts
if [[ ! -f "$BASE_IMAGE" ]]; then
  echo "Error: Base image '$BASE_IMAGE' not found." >&2
  exit 1
fi
if [[ -e "$OVERLAY_IMAGE" ]]; then
  echo "Error: Overlay image '$OVERLAY_IMAGE' already exists." >&2
  exit 1
fi
OVERLAY_ABS="$(realpath -m "$OVERLAY_IMAGE")"
if [[ ! -d "$(dirname "$OVERLAY_ABS")" ]]; then
  echo "Error: Parent directory '$(dirname "$OVERLAY_ABS")' does not exist." >&2
  exit 1
fi
if [[ -n "$DISK_SIZE" && ! "$DISK_SIZE" =~ ^\+?[0-9]+([.][0-9]+)?[KMGTPE]$ ]]; then
  echo "Error: Invalid disk size '$DISK_SIZE' (include a unit like 20G, 50G, or +10G)." >&2
  exit 1
fi
if [[ -n "$RESIZE_PART" && ! "$RESIZE_PART" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: --resize-part must be a positive partition number." >&2
  exit 1
fi
if [[ -n "$FIRMWARE_MODE" && "$FIRMWARE_MODE" != "bios" && "$FIRMWARE_MODE" != "uefi" ]]; then
  echo "Error: Firmware mode must be 'bios' or 'uefi' (got '$FIRMWARE_MODE')." >&2
  exit 1
fi
if [[ "${#GUEST_HOSTNAME}" -gt 253 || ! "$GUEST_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
  echo "Error: Invalid hostname '$GUEST_HOSTNAME' (use RFC 1123 letters, digits, hyphens, and optional dots)." >&2
  exit 1
fi
if [[ ! "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  echo "Error: Invalid username '$ADMIN_USER'." >&2
  exit 1
fi
if [[ "$ADMIN_USER" == "root" ]]; then
  echo "Error: Administrator username must be a separate account from 'root'." >&2
  exit 1
fi
if [[ -n "$ADMIN_UID" && ! "$ADMIN_UID" =~ ^[0-9]+$ ]]; then
  echo "Error: UID must be numeric." >&2
  exit 1
fi

if [[ "$BOOT_VM" == "yes" ]]; then
  if ! command -v virt-install >/dev/null 2>&1; then
    echo "Error: 'virt-install' is not installed (install package 'virtinst')." >&2
    exit 1
  fi

  FIRMWARE_MODE="${FIRMWARE_MODE:-bios}"
  if [[ "$FIRMWARE_MODE" == "uefi" && ("$LIBVIRT_URI" == "qemu:///system" || "$LIBVIRT_URI" == "qemu:///session") ]]; then
    if ! host_has_uefi_firmware; then
      echo "Error: UEFI firmware not found on this host. Install it first: sudo apt install ovmf" >&2
      exit 1
    fi
  fi

  if [[ "$FIRMWARE_MODE" == "uefi" ]]; then
    BOOT_FIRMWARE_ARG="uefi"
  else
    BOOT_FIRMWARE_ARG="uefi=off"
  fi

  VM_NAME="${VM_NAME:-$SHORT_HOST}"
  VM_MEMORY="${VM_MEMORY:-2048}"
  VM_VCPUS="${VM_VCPUS:-2}"
  LIBVIRT_NET="${LIBVIRT_NET:-network=default}"

  if [[ ! "$VM_NAME" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "Error: Invalid libvirt VM name '$VM_NAME'." >&2
    exit 1
  fi
  if [[ ! "$VM_MEMORY" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: VM memory must be a positive integer in MiB." >&2
    exit 1
  fi
  if [[ ! "$VM_VCPUS" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: VM vCPUs must be a positive integer." >&2
    exit 1
  fi
  if command -v virsh >/dev/null 2>&1 && virsh --connect "$LIBVIRT_URI" dominfo "$VM_NAME" >/dev/null 2>&1; then
    echo "Error: A libvirt domain named '$VM_NAME' already exists on '$LIBVIRT_URI'." >&2
    exit 1
  fi

  if [[ -z "$OS_VARIANT" ]]; then
    if virt-install --osinfo list 2>/dev/null | grep -qw 'debian13'; then
      OS_VARIANT="debian13"
    elif virt-install --osinfo list 2>/dev/null | grep -qw 'debian12'; then
      OS_VARIANT="debian12"
    else
      OS_VARIANT="generic"
    fi
  fi

  if [[ "$LIBVIRT_NET" == *=* ]]; then
    NET_ARG="$LIBVIRT_NET"
  else
    NET_ARG="network=${LIBVIRT_NET}"
  fi
  if [[ "$NET_ARG" != *model=* ]]; then
    NET_ARG="${NET_ARG},model=virtio"
  fi
fi

# Set up secure temporary workspace, NBD tracking, and automatic cleanup
TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
OVERLAY_CREATED=0
ACTIVE_NBD=""

disconnect_nbd() {
  if [[ -d "${TMP_DIR:-}/fs_mnt" ]] && mountpoint -q "${TMP_DIR}/fs_mnt" 2>/dev/null; then
    umount "${TMP_DIR}/fs_mnt" >/dev/null 2>&1 || true
  fi
  if [[ -n "${ACTIVE_NBD:-}" ]]; then
    qemu-nbd --disconnect "$ACTIVE_NBD" >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || sleep 1
    ACTIVE_NBD=""
  fi
}

cleanup() {
  disconnect_nbd
  rm -rf "$TMP_DIR"
  if [[ "$OVERLAY_CREATED" -eq 1 ]]; then
    rm -f "$OVERLAY_ABS"
  fi
}
trap cleanup EXIT

# Collect, validate, and stage SSH public keys into individual temp files
declare -a SSH_KEY_FILES=()
declare -A SSH_SEEN=()

add_ssh_pubkey() {
  local key_line="$1"
  local source_label="$2"
  key_line="${key_line//$'\r'/}"
  key_line="${key_line#"${key_line%%[![:space:]]*}"}"
  key_line="${key_line%"${key_line##*[![:space:]]}"}"
  [[ -z "$key_line" || "${key_line:0:1}" == "#" ]] && return 0

  local chk_file="$TMP_DIR/ssh_check.pub"
  printf '%s\n' "$key_line" >"$chk_file"

  if command -v ssh-keygen >/dev/null 2>&1; then
    if ! ssh-keygen -lf "$chk_file" >/dev/null 2>&1; then
      echo "Error: Invalid SSH public key in ${source_label}: '${key_line}'" >&2
      exit 1
    fi
  elif [[ ! "$key_line" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
    echo "Error: Invalid SSH public key format in ${source_label}: '${key_line}'" >&2
    exit 1
  fi
  rm -f "$chk_file"

  local key_id
  key_id="$(printf '%s' "$key_line" | awk '{print $1 " " $2}')"
  if [[ -z "${SSH_SEEN[$key_id]:-}" ]]; then
    SSH_SEEN["$key_id"]=1
    local staged_file="$TMP_DIR/ssh_key_$((${#SSH_KEY_FILES[@]} + 1)).pub"
    install -m 600 /dev/null "$staged_file"
    printf '%s\n' "$key_line" >"$staged_file"
    SSH_KEY_FILES+=("$staged_file")
  fi
}

if [[ "${#SSH_KEY_SOURCE_FILES[@]}" -gt 0 ]]; then
  for src_key_file in "${SSH_KEY_SOURCE_FILES[@]}"; do
    if [[ ! -f "$src_key_file" || ! -r "$src_key_file" ]]; then
      echo "Error: SSH public key file '$src_key_file' not found or not readable." >&2
      exit 1
    fi
    key_line_num=0
    while IFS= read -r kline || [[ -n "$kline" ]]; do
      key_line_num=$((key_line_num + 1))
      add_ssh_pubkey "$kline" "${src_key_file}:${key_line_num}"
    done <"$src_key_file"
  done
fi

if [[ "${#SSH_PUBKEY_ARGS[@]}" -gt 0 ]]; then
  for raw_key in "${SSH_PUBKEY_ARGS[@]}"; do
    add_ssh_pubkey "$raw_key" "--ssh-pubkey"
  done
fi

HAS_SSH_KEYS="no"
if [[ "${#SSH_KEY_FILES[@]}" -gt 0 ]]; then
  HAS_SSH_KEYS="yes"
elif [[ "${#SSH_KEY_SOURCE_FILES[@]}" -gt 0 ]]; then
  echo "Error: No valid SSH public keys found in the specified key file(s)." >&2
  exit 1
fi

# Collect, validate, and deduplicate package names
declare -a PKG_LIST=()
declare -A PKG_SEEN=()

add_package() {
  local pkg="$1"
  [[ -z "$pkg" ]] && return 0
  if [[ ! "$pkg" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]]; then
    echo "Error: Invalid Debian package name '$pkg'." >&2
    exit 1
  fi
  if [[ -z "${PKG_SEEN[$pkg]:-}" ]]; then
    PKG_SEEN["$pkg"]=1
    PKG_LIST+=("$pkg")
  fi
}

if [[ -n "$PACKAGES_INPUT" ]]; then
  while IFS= read -r tok; do
    add_package "$tok"
  done < <(printf '%s\n' "$PACKAGES_INPUT" | tr ', \t' '\n\n\n')
fi

if [[ -n "$PACKAGE_FILE" ]]; then
  if [[ ! -f "$PACKAGE_FILE" || ! -r "$PACKAGE_FILE" ]]; then
    echo "Error: Package file '$PACKAGE_FILE' not found or not readable." >&2
    exit 1
  fi
  line_num=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_num=$((line_num + 1))
    line="${line%%#*}"
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    if [[ "$line" =~ [[:space:],] ]]; then
      echo "Error: '$PACKAGE_FILE' line $line_num must list only one package per line (found '$line')." >&2
      exit 1
    fi
    add_package "$line"
  done <"$PACKAGE_FILE"
fi

join_by_comma() {
  local IFS=','
  printf '%s' "$*"
}

PKG_CSV=""
HAS_PACKAGES="no"
if [[ "${#PKG_LIST[@]}" -gt 0 ]]; then
  PKG_CSV="$(join_by_comma "${PKG_LIST[@]}")"
  HAS_PACKAGES="yes"
elif [[ -n "$PACKAGE_FILE" ]]; then
  echo "Warning: '$PACKAGE_FILE' had no active package names; skipping package install." >&2
fi

# Normalize DNS server lists across ifupdown, systemd-networkd, Netplan, and NetworkManager
DNS_SPACE="$(echo "$DNS_INPUT" | tr ',' ' ' | xargs)"
DNS_YAML="$(echo "$DNS_SPACE" | sed 's/ /, /g')"
DNS_SEMI="$(echo "$DNS_SPACE" | tr ' ' ';')"

# Capture root password silently
while true; do
  read -r -s -p "Enter password for 'root': " ROOT_PASS
  echo
  if [[ -z "$ROOT_PASS" ]]; then
    echo "Error: Root password cannot be empty." >&2
    continue
  fi
  read -r -s -p "Confirm password for 'root': " ROOT_PASS_CONFIRM
  echo
  if [[ "$ROOT_PASS" != "$ROOT_PASS_CONFIRM" ]]; then
    echo "Error: Root passwords do not match. Try again." >&2
    continue
  fi
  break
done

# Capture unique administrator password silently
while true; do
  read -r -s -p "Enter unique password for '${ADMIN_USER}': " ADMIN_PASS
  echo
  if [[ -z "$ADMIN_PASS" ]]; then
    echo "Error: Password for '${ADMIN_USER}' cannot be empty." >&2
    continue
  fi
  if [[ "$ADMIN_PASS" == "$ROOT_PASS" ]]; then
    echo "Error: '${ADMIN_USER}' password must be different from the 'root' password." >&2
    continue
  fi
  read -r -s -p "Confirm password for '${ADMIN_USER}': " ADMIN_PASS_CONFIRM
  echo
  if [[ "$ADMIN_PASS" != "$ADMIN_PASS_CONFIRM" ]]; then
    echo "Error: Passwords for '${ADMIN_USER}' do not match. Try again." >&2
    continue
  fi
  break
done

ROOT_PW_FILE="$TMP_DIR/root_pw_secret"
ADMIN_PW_FILE="$TMP_DIR/admin_pw_secret"
install -m 600 /dev/null "$ROOT_PW_FILE"
install -m 600 /dev/null "$ADMIN_PW_FILE"
printf '%s\n' "$ROOT_PASS" >"$ROOT_PW_FILE"
printf '%s\n' "$ADMIN_PASS" >"$ADMIN_PW_FILE"
unset ROOT_PASS ROOT_PASS_CONFIRM ADMIN_PASS ADMIN_PASS_CONFIRM

# Offline partition + filesystem expansion helper via qemu-nbd
expand_overlay_offline() {
  if [[ "$EUID" -ne 0 ]]; then
    return 1
  fi
  for tool in qemu-nbd sfdisk blkid; do
    command -v "$tool" >/dev/null 2>&1 || return 1
  done
  if [[ ! -d /sys/class/block/nbd0 ]]; then
    modprobe nbd max_part=16 >/dev/null 2>&1 || return 1
    udevadm settle >/dev/null 2>&1 || sleep 1
  fi

  local free_nbd="" nbd_path nbd_name
  for nbd_path in /sys/class/block/nbd[0-9]*; do
    [[ -e "$nbd_path" ]] || continue
    nbd_name="$(basename "$nbd_path")"
    [[ "$nbd_name" =~ ^nbd[0-9]+$ ]] || continue
    if [[ ! -e "${nbd_path}/pid" ]]; then
      free_nbd="/dev/${nbd_name}"
      break
    fi
  done
  [[ -n "$free_nbd" ]] || return 1

  ACTIVE_NBD="$free_nbd"
  qemu-nbd --connect="$ACTIVE_NBD" --format=qcow2 "$OVERLAY_ABS"
  udevadm settle >/dev/null 2>&1 || sleep 1
  partprobe "$ACTIVE_NBD" >/dev/null 2>&1 || partx -u "$ACTIVE_NBD" >/dev/null 2>&1 || true
  udevadm settle >/dev/null 2>&1 || sleep 1

  local nbd_base target_part_num="" target_part_dev="" max_start=-1
  local pdir pnum pstart psize pdev
  nbd_base="$(basename "$ACTIVE_NBD")"

  for pdir in "/sys/class/block/${nbd_base}/${nbd_base}p"*; do
    [[ -d "$pdir" && -f "${pdir}/partition" && -f "${pdir}/start" ]] || continue
    pnum="$(<"${pdir}/partition")"
    pstart="$(<"${pdir}/start")"
    psize="$(<"${pdir}/size")"
    pdev="/dev/$(basename "$pdir")"
    if [[ -n "$RESIZE_PART" ]]; then
      if [[ "$pnum" == "$RESIZE_PART" ]]; then
        target_part_num="$pnum"
        target_part_dev="$pdev"
        break
      fi
    else
      [[ "$psize" -le 2 ]] && continue
      if ((pstart > max_start)); then
        max_start="$pstart"
        target_part_num="$pnum"
        target_part_dev="$pdev"
      fi
    fi
  done

  if [[ -z "$target_part_num" || ! -b "$target_part_dev" ]]; then
    echo "Warning: Could not identify target partition on '$ACTIVE_NBD' for offline expansion." >&2
    disconnect_nbd
    return 1
  fi

  local fstype pt_type
  fstype="$(blkid -s TYPE -o value "$target_part_dev" || true)"
  if [[ "$fstype" == "swap" ]]; then
    echo "Warning: Trailing partition ${target_part_num} is swap; cannot expand root past swap automatically." >&2
    disconnect_nbd
    return 0
  fi

  pt_type="$(blkid -s PTTYPE -o value "$ACTIVE_NBD" || true)"
  if [[ "$pt_type" == "gpt" ]]; then
    sfdisk --relocate gpt-bak-std "$ACTIVE_NBD" >/dev/null 2>&1 || true
  fi

  echo "Expanding partition ${target_part_num} (${fstype:-unknown}) to fill ${DISK_SIZE}..."
  if command -v growpart >/dev/null 2>&1; then
    growpart "$ACTIVE_NBD" "$target_part_num" >/dev/null 2>&1 || true
  else
    echo ", +" | sfdisk -N "$target_part_num" --force "$ACTIVE_NBD" >/dev/null
  fi
  partprobe "$ACTIVE_NBD" >/dev/null 2>&1 || partx -u "$ACTIVE_NBD" >/dev/null 2>&1 || blockdev --rereadpt "$ACTIVE_NBD" >/dev/null 2>&1 || true
  udevadm settle >/dev/null 2>&1 || sleep 1

  case "$fstype" in
  ext2 | ext3 | ext4)
    local fsck_rc=0
    e2fsck -fy "$target_part_dev" >/dev/null 2>&1 || fsck_rc=$?
    if ((fsck_rc > 2)); then
      echo "Error: e2fsck failed on '$target_part_dev' (exit code $fsck_rc)." >&2
      exit 1
    fi
    resize2fs "$target_part_dev"
    ;;
  xfs)
    if command -v xfs_growfs >/dev/null 2>&1; then
      mkdir -p "$TMP_DIR/fs_mnt"
      mount "$target_part_dev" "$TMP_DIR/fs_mnt"
      xfs_growfs "$TMP_DIR/fs_mnt" >/dev/null
      umount "$TMP_DIR/fs_mnt"
    else
      disconnect_nbd
      return 1
    fi
    ;;
  btrfs)
    if command -v btrfs >/dev/null 2>&1; then
      mkdir -p "$TMP_DIR/fs_mnt"
      mount "$target_part_dev" "$TMP_DIR/fs_mnt"
      btrfs filesystem resize max "$TMP_DIR/fs_mnt" >/dev/null
      umount "$TMP_DIR/fs_mnt"
    else
      disconnect_nbd
      return 1
    fi
    ;;
  *)
    echo "Warning: Partition ${target_part_num} expanded, but filesystem '${fstype:-unknown}' must be grown inside the guest." >&2
    ;;
  esac

  disconnect_nbd
  return 0
}

# Build the guest customization script in strict POSIX /bin/sh (dash-safe)
GUEST_SCRIPT="$TMP_DIR/guest-setup.sh"
cat >"$GUEST_SCRIPT" <<EOF
#!/bin/sh
set -eu

GUEST_HOSTNAME=$(sh_quote "$GUEST_HOSTNAME")
SHORT_HOST=$(sh_quote "$SHORT_HOST")
ADMIN_USER=$(sh_quote "$ADMIN_USER")
ADMIN_UID=$(sh_quote "$ADMIN_UID")
NET_MODE=$(sh_quote "$NET_MODE")
IFACE=$(sh_quote "$IFACE")
STATIC_IP=$(sh_quote "$STATIC_IP")
GATEWAY=$(sh_quote "$GATEWAY")
DNS_SPACE=$(sh_quote "$DNS_SPACE")
DNS_YAML=$(sh_quote "$DNS_YAML")
DNS_SEMI=$(sh_quote "$DNS_SEMI")
DISABLE_IPV6=$(sh_quote "$DISABLE_IPV6")
HAS_PACKAGES=$(sh_quote "$HAS_PACKAGES")
REGEN_HOST_KEYS=$(sh_quote "$REGEN_HOST_KEYS")
HAS_SSH_KEYS=$(sh_quote "$HAS_SSH_KEYS")
DEBUG_GUEST=$(sh_quote "$DEBUG_MODE")
EOF

cat >>"$GUEST_SCRIPT" <<'EOF'
if [ "$DEBUG_GUEST" = "yes" ]; then
    set -x
fi

# Enforce normalized, valid NET_MODE in pure POSIX sh
NET_MODE="$(printf '%s' "$NET_MODE" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z')"
case "$NET_MODE" in
    dhcp|static) ;;
    *)
        echo "Error: Guest setup received invalid NET_MODE='${NET_MODE}'." >&2
        exit 1
        ;;
esac
if [ "$NET_MODE" = "static" ] && { [ -z "$STATIC_IP" ] || [ -z "$GATEWAY" ]; }; then
    echo "Error: Static networking requires non-empty STATIC_IP and GATEWAY." >&2
    exit 1
fi

is_unit_enabled() {
    command -v systemctl >/dev/null 2>&1 && systemctl is-enabled "$1" >/dev/null 2>&1
}

write_static_resolv_if_unmanaged() {
    if [ -z "$DNS_SPACE" ]; then
        return 0
    fi
    if ! is_unit_enabled systemd-resolved.service && [ ! -L /etc/resolv.conf ]; then
        : > /etc/resolv.conf
        for ns in $DNS_SPACE; do
            printf 'nameserver %s\n' "$ns" >> /etc/resolv.conf
        done
    fi
}

# 1. Align /etc/hosts with hostname and keep cloud-init from overwriting it
case "$GUEST_HOSTNAME" in
    *.*) HOSTS_LINE="127.0.1.1 ${GUEST_HOSTNAME} ${SHORT_HOST}" ;;
    *)   HOSTS_LINE="127.0.1.1 ${SHORT_HOST}" ;;
esac

if [ ! -f /etc/hosts ]; then
    printf '127.0.0.1\tlocalhost\n' > /etc/hosts
fi

if grep -qE '^[[:space:]]*127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i -E "s|^[[:space:]]*127\.0\.1\.1[[:space:]].*|${HOSTS_LINE}|" /etc/hosts
else
    printf '%s\n' "$HOSTS_LINE" >> /etc/hosts
fi

if [ -d /etc/cloud/cloud.cfg.d ]; then
    cat > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg <<'HOSTCFG'
preserve_hostname: true
HOSTCFG
    cat > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg <<'NETCFG'
network: {config: disabled}
NETCFG
fi

# 2. Create or update administrator user and grant sudo access
if ! id -u "$ADMIN_USER" >/dev/null 2>&1; then
    if getent group "$ADMIN_USER" >/dev/null 2>&1; then
        if [ -n "$ADMIN_UID" ]; then
            useradd -m -g "$ADMIN_USER" -u "$ADMIN_UID" -s /bin/bash "$ADMIN_USER"
        else
            useradd -m -g "$ADMIN_USER" -s /bin/bash "$ADMIN_USER"
        fi
    else
        if [ -n "$ADMIN_UID" ]; then
            useradd -m -u "$ADMIN_UID" -s /bin/bash "$ADMIN_USER"
        else
            useradd -m -s /bin/bash "$ADMIN_USER"
        fi
    fi
elif [ -n "$ADMIN_UID" ]; then
    CURRENT_UID="$(id -u "$ADMIN_USER")"
    if [ "$CURRENT_UID" != "$ADMIN_UID" ]; then
        usermod -u "$ADMIN_UID" "$ADMIN_USER"
    fi
fi

if getent group sudo >/dev/null 2>&1; then
    usermod -aG sudo "$ADMIN_USER"
fi

# 3. Detect active guest network stack and write matching configuration
NET_BACKEND=""
if command -v netplan >/dev/null 2>&1 && [ -d /etc/netplan ]; then
    NET_BACKEND="netplan"
elif is_unit_enabled NetworkManager.service && command -v nmcli >/dev/null 2>&1; then
    NET_BACKEND="networkmanager"
elif is_unit_enabled systemd-networkd.service; then
    NET_BACKEND="networkd"
elif command -v ifup >/dev/null 2>&1 || is_unit_enabled networking.service; then
    NET_BACKEND="ifupdown"
elif [ -d /etc/systemd/network ]; then
    NET_BACKEND="networkd"
else
    NET_BACKEND="ifupdown"
fi
echo "Configuring guest networking (mode=${NET_MODE}, disable-ipv6=${DISABLE_IPV6}) via backend: ${NET_BACKEND}"

if [ "$NET_MODE" = "static" ] && is_unit_enabled dhcpcd.service; then
    systemctl disable dhcpcd.service >/dev/null 2>&1 || true
fi

case "$NET_BACKEND" in
    netplan)
        rm -f /etc/netplan/*.yaml /etc/systemd/network/*.network
        NET_IFACE="${IFACE:-e*}"
        case "$NET_MODE" in
            dhcp)
                {
                    echo "network:"
                    echo "  version: 2"
                    echo "  renderer: networkd"
                    echo "  ethernets:"
                    echo "    primary:"
                    echo "      match:"
                    echo "        name: \"${NET_IFACE}\""
                    echo "      dhcp4: true"
                    echo "      dhcp-identifier: mac"
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "      dhcp6: false"
                        echo "      accept-ra: false"
                        echo "      link-local: []"
                    else
                        echo "      dhcp6: true"
                    fi
                } > /etc/netplan/01-netcfg.yaml
                if grep -Eq 'dhcp4:[[:space:]]*false' /etc/netplan/01-netcfg.yaml; then
                    echo "Error: Netplan DHCP verification failed." >&2
                    exit 1
                fi
                ;;
            static)
                {
                    echo "network:"
                    echo "  version: 2"
                    echo "  renderer: networkd"
                    echo "  ethernets:"
                    echo "    primary:"
                    echo "      match:"
                    echo "        name: \"${NET_IFACE}\""
                    echo "      dhcp4: false"
                    echo "      dhcp6: false"
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "      accept-ra: false"
                        echo "      link-local: []"
                    fi
                    echo "      addresses:"
                    echo "        - ${STATIC_IP}"
                    echo "      routes:"
                    echo "        - to: default"
                    echo "          via: ${GATEWAY}"
                    if [ -n "$DNS_YAML" ]; then
                        echo "      nameservers:"
                        echo "        addresses: [${DNS_YAML}]"
                    fi
                } > /etc/netplan/01-netcfg.yaml
                write_static_resolv_if_unmanaged
                ;;
        esac
        chmod 600 /etc/netplan/01-netcfg.yaml
        netplan generate >/dev/null 2>&1 || true
        ;;

    networkd)
        mkdir -p /etc/systemd/network
        rm -f /etc/systemd/network/*.network /etc/network/interfaces.d/* 2>/dev/null || true
        NET_MATCH="${IFACE:-en* eth*}"
        case "$NET_MODE" in
            dhcp)
                {
                    echo "[Match]"
                    echo "Name=${NET_MATCH}"
                    echo ""
                    echo "[Network]"
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "DHCP=ipv4"
                        echo "IPv6AcceptRA=no"
                        echo "LinkLocalAddressing=no"
                    else
                        echo "DHCP=yes"
                    fi
                    echo ""
                    echo "[DHCPv4]"
                    echo "ClientIdentifier=mac"
                } > /etc/systemd/network/05-primary.network
                if grep -Eq '^DHCP=no$' /etc/systemd/network/05-primary.network; then
                    echo "Error: systemd-networkd DHCP verification failed on 05-primary.network." >&2
                    exit 1
                fi
                ;;
            static)
                {
                    echo "[Match]"
                    echo "Name=${NET_MATCH}"
                    echo ""
                    echo "[Network]"
                    echo "DHCP=no"
                    echo "Address=${STATIC_IP}"
                    echo "Gateway=${GATEWAY}"
                    for ns in $DNS_SPACE; do
                        echo "DNS=${ns}"
                    done
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "IPv6AcceptRA=no"
                        echo "LinkLocalAddressing=no"
                    fi
                } > /etc/systemd/network/05-primary.network
                write_static_resolv_if_unmanaged
                ;;
        esac
        chmod 644 /etc/systemd/network/05-primary.network
        echo "--- Active /etc/systemd/network/05-primary.network ---"
        cat /etc/systemd/network/05-primary.network
        echo "-----------------------------------------------------"
        systemctl enable systemd-networkd.service >/dev/null 2>&1 || true
        if ! is_unit_enabled networking.service && [ -d /etc/network ]; then
            cat > /etc/network/interfaces <<'IFNOTE'
# Networking on this VM is managed by systemd-networkd.
# Active configuration: /etc/systemd/network/05-primary.network
IFNOTE
        fi
        ;;

    networkmanager)
        mkdir -p /etc/NetworkManager/system-connections
        for nmf in /etc/NetworkManager/system-connections/*; do
            if [ -f "$nmf" ] && grep -q 'type=ethernet' "$nmf" 2>/dev/null; then
                rm -f "$nmf"
            fi
        done
        rm -f /etc/network/interfaces.d/* 2>/dev/null || true
        if [ -f /etc/network/interfaces ]; then
            cat > /etc/network/interfaces <<'NMLO'
auto lo
iface lo inet loopback
NMLO
        fi
        CONN_UUID="$(cat /proc/sys/kernel/random/uuid)"
        case "$NET_MODE" in
            dhcp)
                {
                    echo "[connection]"
                    echo "id=primary"
                    echo "uuid=${CONN_UUID}"
                    echo "type=ethernet"
                    echo "autoconnect=true"
                    if [ -n "$IFACE" ]; then
                        echo "interface-name=${IFACE}"
                    fi
                    echo ""
                    echo "[ethernet]"
                    echo ""
                    echo "[ipv4]"
                    echo "method=auto"
                    echo ""
                    echo "[ipv6]"
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "method=disabled"
                    else
                        echo "method=auto"
                    fi
                } > /etc/NetworkManager/system-connections/primary.nmconnection
                if grep -Eq '^method=manual$' /etc/NetworkManager/system-connections/primary.nmconnection; then
                    echo "Error: NetworkManager DHCP verification failed." >&2
                    exit 1
                fi
                ;;
            static)
                {
                    echo "[connection]"
                    echo "id=primary"
                    echo "uuid=${CONN_UUID}"
                    echo "type=ethernet"
                    echo "autoconnect=true"
                    if [ -n "$IFACE" ]; then
                        echo "interface-name=${IFACE}"
                    fi
                    echo ""
                    echo "[ethernet]"
                    echo ""
                    echo "[ipv4]"
                    echo "method=manual"
                    echo "address1=${STATIC_IP},${GATEWAY}"
                    if [ -n "$DNS_SEMI" ]; then
                        echo "dns=${DNS_SEMI};"
                    fi
                    echo ""
                    echo "[ipv6]"
                    if [ "$DISABLE_IPV6" = "yes" ]; then
                        echo "method=disabled"
                    else
                        echo "method=auto"
                    fi
                } > /etc/NetworkManager/system-connections/primary.nmconnection
                ;;
        esac
        chmod 600 /etc/NetworkManager/system-connections/primary.nmconnection
        ;;

    ifupdown)
        mkdir -p /etc/network /etc/network/interfaces.d
        EXISTING_NIC=""
        if [ -z "$IFACE" ] && [ -f /etc/network/interfaces ]; then
            EXISTING_NIC="$(awk '$1 == "iface" && $2 != "lo" {print $2; exit}' /etc/network/interfaces || true)"
        fi
        rm -f /etc/network/interfaces.d/*
        if is_unit_enabled systemd-networkd.service; then
            systemctl disable systemd-networkd.service >/dev/null 2>&1 || true
        fi
        NET_IFACE="${IFACE:-${EXISTING_NIC:-enp1s0}}"

        case "$NET_MODE" in
            dhcp)
                cat > /etc/network/interfaces <<IFCFG
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ${NET_IFACE}
allow-hotplug ${NET_IFACE}
iface ${NET_IFACE} inet dhcp
IFCFG
                if grep -Eq 'inet[[:space:]]+static' /etc/network/interfaces; then
                    echo "Error: ifupdown DHCP verification failed." >&2
                    exit 1
                fi
                ;;
            static)
                cat > /etc/network/interfaces <<IFCFG
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ${NET_IFACE}
iface ${NET_IFACE} inet static
    address ${STATIC_IP}
    gateway ${GATEWAY}
    dns-nameservers ${DNS_SPACE}
IFCFG
                write_static_resolv_if_unmanaged
                ;;
        esac

        if [ -z "$IFACE" ] && command -v systemctl >/dev/null 2>&1; then
            mkdir -p /usr/local/sbin
            cat > /usr/local/sbin/sync-ifupdown-nic.sh <<'NICSYNC'
#!/bin/sh
set -eu
udevadm settle --timeout=5 >/dev/null 2>&1 || true
cfg_nic="$(awk '$1 == "iface" && $2 != "lo" {print $2; exit}' /etc/network/interfaces || true)"
if [ -z "$cfg_nic" ] || [ -e "/sys/class/net/${cfg_nic}" ]; then
    exit 0
fi
real_nic="$(ls -1 /sys/class/net | grep -E '^(en|eth)' | head -n 1 || true)"
if [ -n "$real_nic" ] && [ "$real_nic" != "$cfg_nic" ]; then
    sed -i -E "s/\b${cfg_nic}\b/${real_nic}/g" /etc/network/interfaces
fi
NICSYNC
            chmod 755 /usr/local/sbin/sync-ifupdown-nic.sh
            cat > /etc/systemd/system/sync-ifupdown-nic.service <<'NICUNIT'
[Unit]
Description=Align /etc/network/interfaces NIC name with detected Ethernet interface
DefaultDependencies=no
After=local-fs.target systemd-remount-fs.service
Before=network-pre.target networking.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sync-ifupdown-nic.sh

[Install]
WantedBy=multi-user.target
NICUNIT
            systemctl enable sync-ifupdown-nic.service >/dev/null 2>&1 || true
        fi
        ;;
esac

# 4. Apply persistent IPv6 sysctl setting
if [ "$DISABLE_IPV6" = "yes" ]; then
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-disable-ipv6.conf <<'SYSCTL'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
SYSCTL
    chmod 644 /etc/sysctl.d/99-disable-ipv6.conf
else
    rm -f /etc/sysctl.d/99-disable-ipv6.conf
fi

# 5. Regenerate unique SSH host keys per overlay
if [ "$REGEN_HOST_KEYS" = "yes" ]; then
    rm -f /etc/ssh/ssh_host_*
    if command -v ssh-keygen >/dev/null 2>&1 && [ -d /etc/ssh ]; then
        ssh-keygen -A
        for priv_key in /etc/ssh/ssh_host_*_key; do
            if [ -f "$priv_key" ]; then
                chmod 600 "$priv_key"
            fi
        done
        for pub_key in /etc/ssh/ssh_host_*_key.pub; do
            if [ -f "$pub_key" ]; then
                chmod 644 "$pub_key"
            fi
        done
        if [ -f /etc/ssh/ssh_host_ed25519_key.pub ]; then
            echo "Generated guest ED25519 SSH host key fingerprint:"
            ssh-keygen -l -E sha256 -f /etc/ssh/ssh_host_ed25519_key.pub
        fi
        if [ -d /etc/cloud/cloud.cfg.d ]; then
            cat > /etc/cloud/cloud.cfg.d/99-preserve-ssh-hostkeys.cfg <<'SSHCFG'
ssh_deletekeys: false
SSHCFG
        fi
    fi
fi

if [ "$HAS_SSH_KEYS" = "yes" ] && [ ! -x /usr/sbin/sshd ]; then
    echo "Warning: SSH public key(s) queued, but openssh-server (/usr/sbin/sshd) is not installed in this image." >&2
fi

# 6. Clean cached .deb archives if packages were installed
if [ "$HAS_PACKAGES" = "yes" ] && command -v apt-get >/dev/null 2>&1; then
    apt-get clean
fi

# 7. Reset machine-id so each overlay generates a unique ID on first boot
: > /etc/machine-id
if [ -f /var/lib/dbus/machine-id ] && [ ! -L /var/lib/dbus/machine-id ]; then
    rm -f /var/lib/dbus/machine-id
    ln -s /etc/machine-id /var/lib/dbus/machine-id
fi
EOF
chmod 700 "$GUEST_SCRIPT"

# Create the QCOW2 overlay linked to the absolute path of the base template
BASE_ABS="$(realpath "$BASE_IMAGE")"
echo "Creating overlay image '$OVERLAY_ABS' backed by '$BASE_ABS'..."
qemu-img create -f qcow2 -F qcow2 -b "$BASE_ABS" "$OVERLAY_ABS"
OVERLAY_CREATED=1

# Resize virtual disk and expand partition + filesystem if requested
NEED_FIRSTBOOT_RESIZE="no"
if [[ -n "$DISK_SIZE" ]]; then
  echo "Resizing overlay virtual disk to '$DISK_SIZE'..."
  qemu-img resize "$OVERLAY_ABS" "$DISK_SIZE"
  if ! expand_overlay_offline; then
    echo "Note: Host NBD offline resize unavailable; scheduling partition and filesystem resize on first boot."
    NEED_FIRSTBOOT_RESIZE="yes"
  fi
fi

# Assemble virt-customize arguments in execution order
VIRT_ARGS=()
if [[ "$DEBUG_MODE" == "yes" ]]; then
  VIRT_ARGS+=(-v)
fi
VIRT_ARGS+=(
  -a "$OVERLAY_ABS"
  --password-crypto sha512
  --hostname "$GUEST_HOSTNAME"
)

if [[ "$NEED_FIRSTBOOT_RESIZE" == "yes" ]]; then
  FB_RESIZE="$TMP_DIR/firstboot-resize.sh"
  cat >"$FB_RESIZE" <<'FBRESIZE'
#!/bin/sh
set -eu
root_src="$(findmnt -n -o SOURCE /)"
disk_dev="/dev/$(lsblk -no PKNAME "$root_src" | head -n 1)"
part_num="$(cat "/sys/class/block/$(basename "$root_src")/partition")"
if command -v sfdisk >/dev/null 2>&1; then
    sfdisk --relocate gpt-bak-std "$disk_dev" >/dev/null 2>&1 || true
fi
if command -v growpart >/dev/null 2>&1; then
    growpart "$disk_dev" "$part_num" || true
else
    echo ", +" | sfdisk -N "$part_num" --force "$disk_dev"
    partx -u "$disk_dev" >/dev/null 2>&1 || true
fi
fstype="$(findmnt -n -o FSTYPE /)"
case "$fstype" in
    ext2|ext3|ext4) resize2fs "$root_src" ;;
    xfs)            xfs_growfs / ;;
    btrfs)          btrfs filesystem resize max / ;;
esac
FBRESIZE
  chmod 700 "$FB_RESIZE"
  VIRT_ARGS+=(--firstboot "$FB_RESIZE")
fi

if [[ "$HAS_PACKAGES" == "yes" ]]; then
  echo "Installing ${#PKG_LIST[@]} package(s): $PKG_CSV"
  VIRT_ARGS+=(--network --install "$PKG_CSV")
fi

VIRT_ARGS+=(--run "$GUEST_SCRIPT")

if [[ "$HAS_SSH_KEYS" == "yes" ]]; then
  echo "Injecting ${#SSH_KEY_FILES[@]} SSH public key(s) for '${ADMIN_USER}' (root=${ROOT_SSH_KEY})..."
  for staged_key in "${SSH_KEY_FILES[@]}"; do
    VIRT_ARGS+=(--ssh-inject "${ADMIN_USER}:file:${staged_key}")
    if [[ "$ROOT_SSH_KEY" == "yes" ]]; then
      VIRT_ARGS+=(--ssh-inject "root:file:${staged_key}")
    fi
  done
fi

VIRT_ARGS+=(
  --root-password "file:$ROOT_PW_FILE"
  --password "${ADMIN_USER}:file:$ADMIN_PW_FILE"
)

echo "Customizing '$OVERLAY_ABS' (hostname=$GUEST_HOSTNAME, net=$NET_MODE, disable-ipv6=$DISABLE_IPV6)..."
virt-customize "${VIRT_ARGS[@]}"

# Mark overlay complete so a subsequent virt-install error does not delete the finished disk
OVERLAY_CREATED=0
echo "Overlay image ready: $OVERLAY_ABS"

# Optionally register and boot the VM in libvirt
if [[ "$BOOT_VM" == "yes" ]]; then
  echo "Registering and starting VM '$VM_NAME' on '$LIBVIRT_URI' (firmware=${FIRMWARE_MODE}, ${VM_VCPUS} vCPUs, ${VM_MEMORY} MiB RAM, os-variant=${OS_VARIANT})..."
  if ! virt-install \
    --connect "$LIBVIRT_URI" \
    --name "$VM_NAME" \
    --memory "$VM_MEMORY" \
    --vcpus "$VM_VCPUS" \
    --os-variant "$OS_VARIANT" \
    --boot "$BOOT_FIRMWARE_ARG" \
    --import \
    --disk "path=${OVERLAY_ABS},format=qcow2,bus=virtio" \
    --network "$NET_ARG" \
    --noautoconsole; then
    echo "Warning: virt-install failed, but your customized image was preserved at '$OVERLAY_ABS'." >&2
    exit 1
  fi
  echo "VM '$VM_NAME' is running (${FIRMWARE_MODE^^}). Attach console with: virsh --connect $LIBVIRT_URI console $VM_NAME"
elif [[ -n "$FIRMWARE_MODE" ]]; then
  if [[ "$FIRMWARE_MODE" == "uefi" ]]; then
    echo "Tip: When importing manually with virt-install, pass '--boot uefi'."
  else
    echo "Tip: When importing manually with virt-install, pass '--boot uefi=off'."
  fi
fi
