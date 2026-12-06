#!/usr/bin/env bash
# Interactive QEMU launch for Neko Linux (UEFI/OVMF).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST="$PROJECT_ROOT/dist"
IMG="${1:-$DIST/neko-linux-x86_64.img}"

if [ ! -f "$IMG" ]; then
  echo "error: image not found: $IMG" >&2
  echo "hint: run ./scripts/build_image.sh first" >&2
  exit 1
fi

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
  echo "error: qemu-system-x86_64 not found" >&2
  exit 2
fi

CODE=""
VARS=""
for p in \
  /usr/share/edk2/x64/OVMF_CODE.4m.fd \
  /usr/share/OVMF/x64/OVMF_CODE.fd \
  /usr/share/edk2-ovmf/x64/OVMF_CODE.fd \
  /usr/share/qemu/OVMF_CODE.fd; do
  [ -f "$p" ] && CODE="$p" && break
done
for p in \
  /usr/share/edk2/x64/OVMF_VARS.4m.fd \
  /usr/share/OVMF/x64/OVMF_VARS.fd \
  /usr/share/edk2-ovmf/x64/OVMF_VARS.fd \
  /usr/share/qemu/OVMF_VARS.fd; do
  [ -f "$p" ] && VARS="$p" && break
done

if [ -z "$CODE" ] || [ -z "$VARS" ]; then
  echo "error: OVMF firmware not found (install edk2-ovmf/ovmf)" >&2
  exit 2
fi

mkdir -p "$DIST"
VARS_COPY="$DIST/OVMF_VARS.run.fd"
cp -f "$VARS" "$VARS_COPY"

KVM_ARGS=()
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  KVM_ARGS=(-enable-kvm -cpu host)
  echo "kvm=on"
else
  echo "kvm=off"
fi

echo "image=$IMG"
echo "ovmf_code=$CODE"
echo "ovmf_vars=$VARS_COPY"
echo "Quit QEMU: Ctrl-A then X (serial stdio mode)"
echo ""

exec qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m 1024M \
  -smp 2 \
  -display none \
  -serial mon:stdio \
  -drive "file=$IMG,format=raw,if=virtio" \
  -drive "if=pflash,format=raw,readonly=on,file=$CODE" \
  -drive "if=pflash,format=raw,file=$VARS_COPY" \
  -no-reboot \
  -name "Neko Linux"
