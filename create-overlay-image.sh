#!/usr/bin/env bash
set -euo pipefail

BASE_IMAGE=""
OVERLAY_IMAGE=""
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

Image & User Options:
  -b, --base FILE             Path to base/template QCOW2 image
  -o, --overlay FILE          Path for new overlay QCOW2 image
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
  -i, --iface NAME            Guest NIC name (default: 'e*' for Netplan, 'enp1s0' for ifupdown)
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
      --vm-name NAME          Libvirt VM name (default: short guest hostname)
      --memory MB             VM RAM in MiB (default: 2048)
      --vcpus COUNT           Virtual CPU count (default: 2)
      --libvirt-net SPEC      Libvirt network (default: 'network=default', or e.g. 'bridge=br0')
      --os-variant NAME       OS variant for virt-install (default: auto-detect debian13)
      --connect URI           Libvirt connection URI (default: qemu:///system)
  -h, --help                  Show this help message
EOF
}

require_arg() {
  if [[ $# -lt 2 || -z "${2:-}" ]]; then
    echo "Error: Option '$1' requires an argument." >&2
    exit 1
  fi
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
    NET_MODE="${2,,}"
    shift 2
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

# Interactive prompts for omitted image, hostname, and user parameters
[[ -z "$BASE_IMAGE" ]] && read -r -p "Base template QCOW2 path: " BASE_IMAGE
[[ -z "$OVERLAY_IMAGE" ]] && read -r -p "New overlay QCOW2 path: " OVERLAY_IMAGE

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
  NET_MODE="${NET_MODE:-dhcp}"
fi

if [[ "$NET_MODE" != "dhcp" && "$NET_MODE" != "static" ]]; then
  echo "Error: Networking mode must be 'dhcp' or 'static'." >&2
  exit 1
fi

if [[ "$NET_MODE" == "static" ]]; then
  [[ -z "$STATIC_IP" ]] && read -r -p "Static IPv4 in CIDR format (e.g., 192.168.122.50/24): " STATIC_IP
  [[ -z "$GATEWAY" ]] && read -r -p "Default IPv4 gateway (e.g., 192.168.122.1): " GATEWAY
  [[ -z "$DNS_INPUT" ]] && read -r -p "DNS servers (default: 1.1.1.1,8.8.8.8): " DNS_INPUT
  DNS_INPUT="${DNS_INPUT:-1.1.1.1,8.8.8.8}"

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

# Interactive prompt for optional virt-install registration and boot
if [[ -z "$BOOT_VM" ]]; then
  read -r -p "Register and boot new VM in libvirt now? [y/N]: " boot_ans
  case "${boot_ans,,}" in
  y | yes)
    BOOT_VM="yes"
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
fi

# Validate paths, hostname, user, and libvirt parameters before password prompts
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

# Set up secure temporary workspace and automatic cleanup early
TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
OVERLAY_CREATED=0

cleanup() {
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

# Normalize DNS server lists for both ifupdown and Netplan YAML
DNS_SPACE="$(echo "$DNS_INPUT" | tr ',' ' ' | xargs)"
DNS_YAML="$(echo "$DNS_SPACE" | sed 's/ /, /g')"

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

# Build the guest customization script
GUEST_SCRIPT="$TMP_DIR/guest-setup.sh"
cat >"$GUEST_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

GUEST_HOSTNAME=$(printf '%q' "$GUEST_HOSTNAME")
SHORT_HOST=$(printf '%q' "$SHORT_HOST")
ADMIN_USER=$(printf '%q' "$ADMIN_USER")
ADMIN_UID=$(printf '%q' "$ADMIN_UID")
NET_MODE=$(printf '%q' "$NET_MODE")
IFACE=$(printf '%q' "$IFACE")
STATIC_IP=$(printf '%q' "$STATIC_IP")
GATEWAY=$(printf '%q' "$GATEWAY")
DNS_SPACE=$(printf '%q' "$DNS_SPACE")
DNS_YAML=$(printf '%q' "$DNS_YAML")
DISABLE_IPV6=$(printf '%q' "$DISABLE_IPV6")
HAS_PACKAGES=$(printf '%q' "$HAS_PACKAGES")
REGEN_HOST_KEYS=$(printf '%q' "$REGEN_HOST_KEYS")
HAS_SSH_KEYS=$(printf '%q' "$HAS_SSH_KEYS")
EOF

cat >>"$GUEST_SCRIPT" <<'EOF'
# 1. Align /etc/hosts with hostname and keep cloud-init from overwriting it
if [[ "$GUEST_HOSTNAME" == *.* ]]; then
    HOSTS_LINE="127.0.1.1 ${GUEST_HOSTNAME} ${SHORT_HOST}"
else
    HOSTS_LINE="127.0.1.1 ${SHORT_HOST}"
fi

if [[ ! -f /etc/hosts ]]; then
    printf '127.0.0.1\tlocalhost\n' > /etc/hosts
fi

if grep -qE '^[[:space:]]*127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i -E "s|^[[:space:]]*127\.0\.1\.1[[:space:]].*|${HOSTS_LINE}|" /etc/hosts
else
    printf '%s\n' "$HOSTS_LINE" >> /etc/hosts
fi

if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    cat > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg <<HOSTCFG
preserve_hostname: true
HOSTCFG
fi

# 2. Create or update administrator user and grant sudo access
if ! id -u "$ADMIN_USER" >/dev/null 2>&1; then
    if [[ -n "$ADMIN_UID" ]]; then
        useradd -m -u "$ADMIN_UID" -s /bin/bash "$ADMIN_USER"
    else
        useradd -m -s /bin/bash "$ADMIN_USER"
    fi
elif [[ -n "$ADMIN_UID" ]]; then
    usermod -u "$ADMIN_UID" "$ADMIN_USER"
fi

if getent group sudo >/dev/null 2>&1; then
    usermod -aG sudo "$ADMIN_USER"
fi

# 3. Configure guest networking (Netplan or /etc/network/interfaces)
if [[ -d /etc/netplan ]]; then
    if [[ -d /etc/cloud/cloud.cfg.d ]]; then
        cat > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg <<NETCFG
network: {config: disabled}
NETCFG
    fi

    rm -f /etc/netplan/*.yaml
    NET_IFACE="${IFACE:-e*}"

    {
        echo "network:"
        echo "  version: 2"
        echo "  renderer: networkd"
        echo "  ethernets:"
        echo "    primary:"
        echo "      match:"
        echo "        name: \"${NET_IFACE}\""
        if [[ "$NET_MODE" == "dhcp" ]]; then
            echo "      dhcp4: true"
            if [[ "$DISABLE_IPV6" == "yes" ]]; then
                echo "      dhcp6: false"
                echo "      accept-ra: false"
                echo "      link-local: []"
            else
                echo "      dhcp6: true"
            fi
        else
            echo "      dhcp4: false"
            echo "      dhcp6: false"
            if [[ "$DISABLE_IPV6" == "yes" ]]; then
                echo "      accept-ra: false"
                echo "      link-local: []"
            fi
            echo "      addresses:"
            echo "        - ${STATIC_IP}"
            echo "      routes:"
            echo "        - to: default"
            echo "          via: ${GATEWAY}"
            if [[ -n "$DNS_YAML" ]]; then
                echo "      nameservers:"
                echo "        addresses: [${DNS_YAML}]"
            fi
        fi
    } > /etc/netplan/01-netcfg.yaml
    chmod 600 /etc/netplan/01-netcfg.yaml
else
    NET_IFACE="${IFACE:-enp1s0}"
    mkdir -p /etc/network
    if [[ "$NET_MODE" == "dhcp" ]]; then
        cat > /etc/network/interfaces <<IFCFG
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ${NET_IFACE}
allow-hotplug ${NET_IFACE}
iface ${NET_IFACE} inet dhcp
IFCFG
    else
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
        if [[ ! -L /etc/resolv.conf ]]; then
            : > /etc/resolv.conf
            for ns in $DNS_SPACE; do
                echo "nameserver $ns" >> /etc/resolv.conf
            done
        fi
    fi
fi

# 4. Apply persistent IPv6 sysctl setting
if [[ "$DISABLE_IPV6" == "yes" ]]; then
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-disable-ipv6.conf <<SYSCTL
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
SYSCTL
    chmod 644 /etc/sysctl.d/99-disable-ipv6.conf
else
    rm -f /etc/sysctl.d/99-disable-ipv6.conf
fi

# 5. Regenerate unique SSH host keys per overlay
if [[ "$REGEN_HOST_KEYS" == "yes" ]]; then
    rm -f /etc/ssh/ssh_host_*
    if command -v ssh-keygen >/dev/null 2>&1 && [[ -d /etc/ssh ]]; then
        ssh-keygen -A
        for priv_key in /etc/ssh/ssh_host_*_key; do
            [[ -f "$priv_key" ]] && chmod 600 "$priv_key"
        done
        for pub_key in /etc/ssh/ssh_host_*_key.pub; do
            [[ -f "$pub_key" ]] && chmod 644 "$pub_key"
        done
        if [[ -f /etc/ssh/ssh_host_ed25519_key.pub ]]; then
            echo "Generated guest ED25519 SSH host key fingerprint:"
            ssh-keygen -l -E sha256 -f /etc/ssh/ssh_host_ed25519_key.pub
        fi
        if [[ -d /etc/cloud/cloud.cfg.d ]]; then
            cat > /etc/cloud/cloud.cfg.d/99-preserve-ssh-hostkeys.cfg <<SSHCFG
ssh_deletekeys: false
SSHCFG
        fi
    fi
fi

if [[ "$HAS_SSH_KEYS" == "yes" && ! -x /usr/sbin/sshd ]]; then
    echo "Warning: SSH public key(s) queued, but openssh-server (/usr/sbin/sshd) is not installed in this image." >&2
fi

# 6. Clean cached .deb archives if packages were installed
if [[ "$HAS_PACKAGES" == "yes" ]] && command -v apt-get >/dev/null 2>&1; then
    apt-get clean
fi

# 7. Reset machine-id so each overlay generates a unique ID and DHCP lease on first boot
: > /etc/machine-id
if [[ -f /var/lib/dbus/machine-id && ! -L /var/lib/dbus/machine-id ]]; then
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

# Assemble virt-customize arguments in execution order
VIRT_ARGS=(
  -a "$OVERLAY_ABS"
  --password-crypto sha512
  --hostname "$GUEST_HOSTNAME"
)

if [[ "$HAS_PACKAGES" == "yes" ]]; then
  echo "Installing ${#PKG_LIST[@]} package(s): $PKG_CSV"
  VIRT_ARGS+=(--network --install "$PKG_CSV")
fi

# Run guest setup BEFORE --ssh-inject so ADMIN_USER and its final UID exist first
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

echo "Customizing '$OVERLAY_ABS' (hostname=$GUEST_HOSTNAME, net=$NET_MODE, disable-ipv6=$DISABLE_IPV6, regen-host-keys=$REGEN_HOST_KEYS)..."
virt-customize "${VIRT_ARGS[@]}"

# Mark overlay complete so a subsequent virt-install error does not delete the finished disk
OVERLAY_CREATED=0
echo "Overlay image ready: $OVERLAY_ABS"

# Optionally register and boot the VM in libvirt
if [[ "$BOOT_VM" == "yes" ]]; then
  echo "Registering and starting VM '$VM_NAME' on '$LIBVIRT_URI' (${VM_VCPUS} vCPUs, ${VM_MEMORY} MiB RAM, os-variant=${OS_VARIANT})..."
  if ! virt-install \
    --connect "$LIBVIRT_URI" \
    --name "$VM_NAME" \
    --memory "$VM_MEMORY" \
    --vcpus "$VM_VCPUS" \
    --os-variant "$OS_VARIANT" \
    --import \
    --disk "path=${OVERLAY_ABS},format=qcow2,bus=virtio" \
    --network "$NET_ARG" \
    --noautoconsole; then
    echo "Warning: virt-install failed, but your customized image was preserved at '$OVERLAY_ABS'." >&2
    exit 1
  fi
  echo "VM '$VM_NAME' is running. Attach console with: virsh --connect $LIBVIRT_URI console $VM_NAME"
fi
