#!/usr/bin/env bash
set -euo pipefail

SRC_IMAGE="${1:-}"
TEMPLATE_PATH="${2:-/var/lib/libvirt/images/debian-13-template.qcow2}"
TARGET_SIZE="${3:-}" # Optional virtual size, e.g., 20G

if [[ -z "$SRC_IMAGE" || ! -f "$SRC_IMAGE" ]]; then
    echo "Usage: $0 <downloaded-image.qcow2> [template-destination.qcow2] [optional-size, e.g. 20G]" >&2
    exit 1
fi

if [[ -e "$TEMPLATE_PATH" ]]; then
    echo "Error: Destination '$TEMPLATE_PATH' already exists." >&2
    exit 1
fi

# Copy into libvirt storage so your original download stays untouched
cp --sparse=always "$SRC_IMAGE" "$TEMPLATE_PATH"

# Optionally expand the virtual disk (official Debian cloud images default to ~2-3G)
if [[ -n "$TARGET_SIZE" ]]; then
    qemu-img resize "$TEMPLATE_PATH" "$TARGET_SIZE"
fi

# Lock permissions to read-only to help prevent direct writes that would corrupt overlays
chmod 0444 "$TEMPLATE_PATH"
echo "Backing template ready (read-only): $TEMPLATE_PATH"
