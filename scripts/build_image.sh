#!/usr/bin/env bash
# Neko Linux reproducible image builder
#
# Builds a bootable 1GB GPT disk image:
#   p1: ESP (FAT32, 128MB)  - zboot + config + entries
#   p2: ZonexFS root        - kernel/initramfs + full userland
#
# No sudo, no loop mounts. Uses dd + mkfs.vfat + zonex mkfs + zonex-populate.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKSPACE_ROOT="$(cd "$PROJECT_ROOT/.." && pwd)"

ZONEX_SRC="$WORKSPACE_ROOT/zonex"
ZINIT_SRC="$WORKSPACE_ROOT/zinit"
ZBOOT_SRC="$WORKSPACE_ROOT/zboot"
FLUX_SRC="$WORKSPACE_ROOT/flux"

DIST="$PROJECT_ROOT/dist"
STAGING="$DIST/staging-root"
WORK="$DIST/work"
OUT_IMG="$DIST/neko-linux-x86_64.img"

DISK_SIZE_MB="${DISK_SIZE_MB:-1024}"
ESP_SIZE_MB=128
ESP_START_MIB=1
ESP_END_MIB=$((ESP_START_MIB + ESP_SIZE_MB))   # 129 MiB
PART2_START_MIB=$ESP_END_MIB                    # 129 MiB

KERNEL="${KERNEL:-}"
if [ -z "$KERNEL" ]; then
  for k in /boot/vmlinuz-linux-lts /boot/vmlinuz-linux /boot/vmlinuz-*; do
    if [ -f "$k" ]; then KERNEL="$k"; break; fi
  done
fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "error: missing required command: $1" >&2; exit 2; }; }

echo "==> Neko Linux image build"
echo "workspace=$WORKSPACE_ROOT"
echo "project=$PROJECT_ROOT"
echo "kernel=${KERNEL:-<none>}"

need parted
need mkfs.vfat
need dd
need python3
need cpio
need gzip
need cargo
need findmnt || true

if [ -z "$KERNEL" ] || [ ! -f "$KERNEL" ]; then
  echo "error: Linux kernel not found (set KERNEL=/path/to/vmlinuz-linux-lts)" >&2
  exit 2
fi

mkdir -p "$DIST" "$WORK"

# ---------------------------------------------------------------------------
# 1. Build components
# ---------------------------------------------------------------------------
echo "==> [1/8] Build zboot (UEFI x86_64)"
(cd "$ZBOOT_SRC" && cargo build --release --target x86_64-unknown-uefi)
ZBOOT_EFI="$ZBOOT_SRC/target/x86_64-unknown-uefi/release/zboot.efi"
[ -f "$ZBOOT_EFI" ] || { echo "error: zboot.efi not found at $ZBOOT_EFI" >&2; exit 1; }

echo "==> [2/8] Build zonex (release)"
(cd "$ZONEX_SRC" && cargo build --release --features fuse --bin zonex --bin mkfs_zonex --bin zonex_mount)
ZONEX_BIN="$ZONEX_SRC/target/release/zonex"
ZONEX_MKFS="$ZONEX_SRC/target/release/mkfs_zonex"
ZONEX_MOUNT="$ZONEX_SRC/target/release/zonex_mount"
[ -x "$ZONEX_BIN" ] || { echo "error: zonex binary missing" >&2; exit 1; }

echo "==> [3/8] Build zinit + zctl (release)"
(cd "$ZINIT_SRC" && cargo build --release --bin zinit --bin zctl)
ZINIT_BIN="$ZINIT_SRC/target/release/zinit"
ZCTL_BIN="$ZINIT_SRC/target/release/zctl"

echo "==> [4/8] Build flux (release)"
(cd "$FLUX_SRC" && cargo build --release)
FLUX_BIN="$FLUX_SRC/target/release/flux"

echo "==> [5/8] Build zonex-populate helper"
(cd "$PROJECT_ROOT/tools/zonex-populate" && cargo build --release)
POPULATE_BIN="$PROJECT_ROOT/tools/zonex-populate/target/release/zonex-populate"

# ---------------------------------------------------------------------------
# 2. Prepare staging root
# ---------------------------------------------------------------------------
echo "==> [6/8] Assemble staging root"
rm -rf "$STAGING"
mkdir -p "$STAGING"/{bin,sbin,usr/bin,usr/sbin,usr/lib,etc/zinit/services,etc/flux,proc,sys,dev,run,tmp,var/tmp,var/lib/flux/db,boot,root,home,mnt}

chmod 1777 "$STAGING/tmp" "$STAGING/var/tmp"

# Core binaries
install -m 0755 "$ZONEX_BIN"   "$STAGING/usr/bin/zonex"
install -m 0755 "$ZONEX_MKFS"  "$STAGING/usr/bin/mkfs.zonex"
install -m 0755 "$ZONEX_MOUNT" "$STAGING/usr/bin/mount.zonex"
# friendly aliases
ln -sf /usr/bin/mkfs.zonex  "$STAGING/usr/sbin/mkfs.zonex"
ln -sf /usr/bin/mount.zonex "$STAGING/usr/sbin/mount.zonex"
ln -sf /usr/bin/zonex       "$STAGING/usr/bin/zonex-cli" || true

install -m 0755 "$ZINIT_BIN" "$STAGING/usr/bin/zinit"
install -m 0755 "$ZCTL_BIN"  "$STAGING/usr/bin/zctl"
ln -sf /usr/bin/zinit "$STAGING/sbin/init"
ln -sf /usr/bin/zinit "$STAGING/init"

install -m 0755 "$FLUX_BIN" "$STAGING/usr/bin/flux"

# Libraries needed by our binaries (best-effort)
copy_libs() {
  local bin="$1"
  [ -e "$bin" ] || return 0
  if ! command -v ldd >/dev/null 2>&1; then return 0; fi
  ldd "$bin" 2>/dev/null | awk '/=> \// { print $3 } /^\s*\// { print $1 }' | while read -r lib; do
    [ -n "$lib" ] || continue
    [ -e "$lib" ] || continue
    local dst="$STAGING$lib"
    mkdir -p "$(dirname "$dst")"
    if [ ! -e "$dst" ]; then
      cp -L "$lib" "$dst"
    fi
  done
}

for b in "$ZONEX_BIN" "$ZONEX_MKFS" "$ZONEX_MOUNT" "$ZINIT_BIN" "$ZCTL_BIN" "$FLUX_BIN"; do
  copy_libs "$b"
done

# Busybox (system shell/tools). Prefer host busybox; fall back to system bins.
BB=""
if command -v busybox >/dev/null 2>&1; then
  BB="$(command -v busybox)"
elif [ -x /usr/bin/busybox ]; then
  BB="/usr/bin/busybox"
elif [ -x /bin/busybox ]; then
  BB="/bin/busybox"
fi

if [ -n "$BB" ]; then
  install -m 0755 "$BB" "$STAGING/usr/bin/busybox"
  # Install common applets
  for app in sh ash ls cat echo cp mv rm mkdir rmdir ln pwd ps grep sed awk cut tr sort uniq wc head tail tee xargs \
             mount umount find chmod chown chroot env sleep uname hostname id date df du free dmesg \
             vi less more ping wget tar gzip gunzip xz clear reset stty login getty \
             ip ifconfig route nslookup test [ true false kill killall reboot poweroff halt; do
    ln -sf /usr/bin/busybox "$STAGING/bin/$app" 2>/dev/null || true
    ln -sf /usr/bin/busybox "$STAGING/usr/bin/$app" 2>/dev/null || true
  done
  ln -sf /usr/bin/busybox "$STAGING/bin/sh"
  ln -sf /usr/bin/busybox "$STAGING/sbin/poweroff" 2>/dev/null || true
  ln -sf /usr/bin/busybox "$STAGING/sbin/reboot" 2>/dev/null || true
  copy_libs "$BB"
else
  echo "warn: busybox not found on host; copying minimal shell/tools from host"
  for app in sh bash ls cat echo cp mv rm mkdir ln mount umount sleep uname hostname ps grep; do
    p="$(command -v "$app" 2>/dev/null || true)"
    if [ -n "$p" ] && [ -e "$p" ]; then
      cp -L "$p" "$STAGING/bin/$(basename "$p")" 2>/dev/null || true
      copy_libs "$p"
    fi
  done
  [ -x "$STAGING/bin/bash" ] && ln -sf /bin/bash "$STAGING/bin/sh"
fi

# Ensure /bin/sh exists
if [ ! -e "$STAGING/bin/sh" ]; then
  if [ -x "$STAGING/usr/bin/busybox" ]; then
    ln -sf /usr/bin/busybox "$STAGING/bin/sh"
  fi
fi

# FUSE module (for zonex mount)
KREL="$(uname -r)"
FUSE_KO=""
for cand in \
  "/lib/modules/$KREL/kernel/fs/fuse/fuse.ko.xz" \
  "/lib/modules/$KREL/kernel/fs/fuse/fuse.ko.zst" \
  "/lib/modules/$KREL/kernel/fs/fuse/fuse.ko.gz" \
  "/lib/modules/$KREL/kernel/fs/fuse/fuse.ko"; do
  if [ -f "$cand" ]; then FUSE_KO="$cand"; break; fi
done
if [ -n "$FUSE_KO" ]; then
  mkdir -p "$STAGING/lib/modules/$KREL/kernel/fs/fuse"
  cp -L "$FUSE_KO" "$STAGING/lib/modules/$KREL/kernel/fs/fuse/$(basename "$FUSE_KO")"
  echo "fuse.module=$(basename "$FUSE_KO")"
else
  echo "warn: fuse kernel module not found for $KREL (initramfs will try modprobe/assume builtin)"
fi

# /etc basics
cat > "$STAGING/etc/os-release" <<'EOF'
NAME="Neko Linux"
PRETTY_NAME="Neko Linux (Rust Userland)"
ID=neko
ID_LIKE=independent
VERSION="0.1.0"
VERSION_ID="0.1.0"
HOME_URL="https://github.com/nexsus404-gif/neko-linux"
BUG_REPORT_URL="https://github.com/nexsus404-gif/neko-linux/issues"
LOGO=neko
EOF

cat > "$STAGING/etc/hostname" <<'EOF'
neko
EOF

cat > "$STAGING/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 neko
::1       localhost
EOF

cat > "$STAGING/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF

cat > "$STAGING/etc/group" <<'EOF'
root:x:0:
tty:x:5:
disk:x:6:
kmem:x:9:
wheel:x:10:
utmp:x:20:
EOF

cat > "$STAGING/etc/profile" <<'EOF'
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export HOME=/root
export TERM=linux
export LANG=C.UTF-8
export PS1='neko# '
umask 022
if [ -f /etc/os-release ]; then
  . /etc/os-release
fi
EOF

cat > "$STAGING/etc/shells" <<'EOF'
/bin/sh
EOF

mkdir -p "$STAGING/root"
: > "$STAGING/root/.profile"
cat > "$STAGING/root/.profile" <<'EOF'
. /etc/profile
EOF

# Flux repo config (needed both for build-time install and for the live system)
mkdir -p "$STAGING/etc/flux"
if [ -f "$WORKSPACE_ROOT/flux-repo/mirrorlist" ]; then
  cp "$WORKSPACE_ROOT/flux-repo/mirrorlist" "$STAGING/etc/flux/mirrorlist"
else
  cat > "$STAGING/etc/flux/mirrorlist" <<'EOF'
https://nexsus404-gif.github.io/flux-repo
EOF
fi

if [ -f "$WORKSPACE_ROOT/flux-repo/trusted.pub" ]; then
  cp "$WORKSPACE_ROOT/flux-repo/trusted.pub" "$STAGING/etc/flux/trusted.pub"
else
  cat > "$STAGING/etc/flux/trusted.pub" <<'EOF'
0584931c13d7b53c520475bfd9e30894bd61cc249f583115d9650e2792c497d7
EOF
fi

# Install base-system from cloud repo into staging root.
# flux uses chroot when $ROOT/bin/sh exists; hide it so the hook runs on host with ROOT=<staging>.
echo "==> [6b/8] Install base-system from flux repo (network required unless SKIP_BASE_SYSTEM=1)"
if [ "${SKIP_BASE_SYSTEM:-0}" = "1" ]; then
  echo "warn: SKIP_BASE_SYSTEM=1, skipping base-system install"
else
  SH_HIDDEN=""
  if [ -e "$STAGING/bin/sh" ] && [ ! -d "$STAGING/bin/sh" ]; then
    mv "$STAGING/bin/sh" "$STAGING/bin/sh.__build_hidden__"
    SH_HIDDEN=1
  fi
  set +e
  "$FLUX_BIN" --root "$STAGING" sync
  SYNC_RC=$?
  if [ $SYNC_RC -ne 0 ]; then
    echo "warn: flux sync failed (rc=$SYNC_RC). Retrying is possible when network is available."
  fi
  "$FLUX_BIN" --root "$STAGING" install --no-snapshot base-system
  INSTALL_RC=$?
  set -e
  if [ -n "$SH_HIDDEN" ] && [ -e "$STAGING/bin/sh.__build_hidden__" ]; then
    mv "$STAGING/bin/sh.__build_hidden__" "$STAGING/bin/sh"
  fi
  if [ $INSTALL_RC -ne 0 ]; then
    echo "error: flux install base-system failed (rc=$INSTALL_RC)" >&2
    echo "hint: set SKIP_BASE_SYSTEM=1 to build a minimal image without cloud packages" >&2
    exit 1
  fi
fi

# Make sure busybox applets exist even if base-system install was skipped
if [ -x "$STAGING/usr/bin/busybox" ]; then
  "$STAGING/usr/bin/busybox" --install -s "$STAGING/bin" 2>/dev/null || true
  "$STAGING/usr/bin/busybox" --install -s "$STAGING/usr/bin" 2>/dev/null || true
fi
if [ ! -e "$STAGING/bin/sh" ] && [ -x "$STAGING/usr/bin/busybox" ]; then
  ln -sf /usr/bin/busybox "$STAGING/bin/sh"
fi

# zinit configuration
cat > "$STAGING/etc/zinit/system.toml" <<'TOML'
hostname = "neko"
TOML

cat > "$STAGING/etc/zinit/services/neko-banner.toml" <<'TOML'
name = "neko-banner"
command = ["/bin/sh", "-c", "echo '===================================='; echo '  Neko Linux (Rust Userland)'; echo '  zinit PID 1  +  ZonexFS  +  flux'; echo '===================================='; if command -v neko-fetch >/dev/null 2>&1; then neko-fetch || true; elif [ -x /usr/bin/neko-fetch ]; then /usr/bin/neko-fetch || true; fi; echo; echo 'login: root (no password)'; echo"]
restart = "no"
after = []
TOML

cat > "$STAGING/etc/zinit/services/shell-ttyS0.toml" <<'TOML'
name = "shell-ttyS0"
command = ["/bin/sh", "-l"]
restart = "always"
after = ["neko-banner"]
tty = "/dev/ttyS0"
TOML

cat > "$STAGING/etc/zinit/services/shell-tty1.toml" <<'TOML'
name = "shell-tty1"
command = ["/bin/sh", "-l"]
restart = "always"
after = ["neko-banner"]
tty = "/dev/tty1"
TOML

# A tiny helper script for users inside the live system
cat > "$STAGING/usr/bin/neko-info" <<'SH'
#!/bin/sh
set -eu
echo "=== Neko Linux ==="
cat /etc/os-release 2>/dev/null || true
echo
echo "=== zinit ==="
/usr/bin/zctl --json status 2>/dev/null || /usr/bin/zctl status 2>/dev/null || true
echo
echo "=== rootfs (ZonexFS) ==="
/usr/bin/zonex info / 2>/dev/null || /usr/bin/zonex info /dev/vda2 2>/dev/null || true
echo
echo "=== flux packages ==="
/usr/bin/flux list 2>/dev/null || true
SH
chmod 0755 "$STAGING/usr/bin/neko-info"

# ---------------------------------------------------------------------------
# 7. Build initramfs
# ---------------------------------------------------------------------------
echo "==> [7/8] Build initramfs"
INITRD_ROOT="$WORK/initramfs-root"
rm -rf "$INITRD_ROOT"
mkdir -p "$INITRD_ROOT"/{bin,sbin,usr/bin,usr/sbin,etc,proc,sys,dev,run,newroot,tmp,mnt,lib,lib64}

# Binaries for early boot
install -m 0755 "$ZONEX_BIN" "$INITRD_ROOT/usr/bin/zonex"
install -m 0755 "$ZINIT_BIN" "$INITRD_ROOT/usr/bin/zinit"
install -m 0755 "$ZCTL_BIN"  "$INITRD_ROOT/usr/bin/zctl"

# busybox for initramfs
if [ -n "$BB" ]; then
  install -m 0755 "$BB" "$INITRD_ROOT/bin/busybox"
  for app in sh ash mount umount mkdir ls cat echo grep sed awk tr cut switch_root insmod modprobe \
             sleep test [ printf readlink blkid findmnt mdev dmesg uname; do
    ln -sf /bin/busybox "$INITRD_ROOT/bin/$app" 2>/dev/null || true
  done
else
  echo "error: busybox is required to build initramfs" >&2
  exit 2
fi

# libs for initramfs binaries
for b in "$ZONEX_BIN" "$ZINIT_BIN" "$ZCTL_BIN" "$INITRD_ROOT/bin/busybox"; do
  copy_libs_to() {
    local bin="$1" root="$2"
    [ -e "$bin" ] || return 0
    command -v ldd >/dev/null 2>&1 || return 0
    ldd "$bin" 2>/dev/null | awk '/=> \// { print $3 } /^\s*\// { print $1 }' | while read -r lib; do
      [ -n "$lib" ] || continue
      [ -e "$lib" ] || continue
      local dst="$root$lib"
      mkdir -p "$(dirname "$dst")"
      if [ ! -e "$dst" ]; then cp -L "$lib" "$dst"; fi
    done
  }
  copy_libs_to "$b" "$INITRD_ROOT"
done

# fuse module in initramfs too
if [ -n "$FUSE_KO" ]; then
  mkdir -p "$INITRD_ROOT/lib/modules/$KREL/kernel/fs/fuse"
  cp -L "$FUSE_KO" "$INITRD_ROOT/lib/modules/$KREL/kernel/fs/fuse/$(basename "$FUSE_KO")"
fi

# /init script
cat > "$INITRD_ROOT/init" <<'INIT'
#!/bin/sh
set -eu
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

log() { echo "[neko-init] $*" > /dev/console 2>/dev/null || echo "[neko-init] $*"; }
warn() { echo "[neko-init] WARN: $*" > /dev/console 2>/dev/null || echo "[neko-init] WARN: $*"; }
emergency() {
  echo "[neko-init] ERROR: $*" > /dev/console 2>/dev/null || echo "[neko-init] ERROR: $*"
  echo "[neko-init] Dropping to emergency shell. Type 'exit' to continue boot attempt." > /dev/console 2>/dev/null || true
  setsid sh -c 'exec sh </dev/console >/dev/console 2>&1' || sh || true
}

mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || mount -t tmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /run
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true

cmdline=""
[ -r /proc/cmdline ] && read -r cmdline < /proc/cmdline || true
log "cmdline: $cmdline"

zonex_uuid=""
zonex_fsck="auto"
for p in $cmdline; do
  case "$p" in
    zonex.root=UUID=*) zonex_uuid="${p#zonex.root=UUID=}" ;;
    zonex.root=*) zonex_uuid="${p#zonex.root=}" ;;
    zonex.fsck=*) zonex_fsck="${p#zonex.fsck=}" ;;
  esac
done

if [ -z "$zonex_uuid" ]; then
  emergency "missing zonex.root=UUID=... kernel parameter"
fi

# Load FUSE module if /dev/fuse is missing
if [ ! -e /dev/fuse ]; then
  if command -v modprobe >/dev/null 2>&1; then
    modprobe fuse 2>/dev/null || true
  fi
fi
if [ ! -e /dev/fuse ]; then
  # try insmod from packaged module
  krel="$(uname -r)"
  for ko in /lib/modules/"$krel"/kernel/fs/fuse/fuse.ko* /lib/modules/*/kernel/fs/fuse/fuse.ko*; do
    [ -e "$ko" ] || continue
    case "$ko" in
      *.xz)  xz -dc "$ko" > /run/fuse.ko 2>/dev/null && insmod /run/fuse.ko 2>/dev/null || true ;;
      *.gz)  gzip -dc "$ko" > /run/fuse.ko 2>/dev/null && insmod /run/fuse.ko 2>/dev/null || true ;;
      *.zst) zstd -dc "$ko" > /run/fuse.ko 2>/dev/null && insmod /run/fuse.ko 2>/dev/null || true ;;
      *.ko)  insmod "$ko" 2>/dev/null || true ;;
    esac
    [ -e /dev/fuse ] && break
  done
fi

if [ ! -e /dev/fuse ]; then
  emergency "/dev/fuse not available (cannot mount ZonexFS root)"
else
  log "/dev/fuse ready"
fi

# Find zonex root partition by UUID
find_zonex_dev() {
  want="$1"
  # normalize: remove dashes, lowercase
  want_norm=$(echo "$want" | tr 'A-F' 'a-f' | tr -d '-')
  for dev in /dev/vda2 /dev/sda2 /dev/nvme0n1p2 /dev/mmcblk0p2; do
    [ -b "$dev" ] || continue
    if zonex_uuid_matches "$dev" "$want_norm"; then echo "$dev"; return 0; fi
  done
  # scan all block devices
  for dev in /dev/vd[a-z]* /dev/sd[a-z]* /dev/nvme*n*p* /dev/mmcblk*p*; do
    [ -b "$dev" ] || continue
    if zonex_uuid_matches "$dev" "$want_norm"; then echo "$dev"; return 0; fi
  done
  return 1
}

zonex_uuid_matches() {
  dev="$1"; want_norm="$2"
  # read superblock label (32 hex chars at offset 640)
  label=$(dd if="$dev" bs=1 skip=640 count=32 2>/dev/null | tr 'A-F' 'a-f' || true)
  [ -n "$label" ] && [ "$label" = "$want_norm" ] && return 0
  # fallback: use zonex info (json-less) if available
  if command -v zonex >/dev/null 2>&1; then
    info_label=$(/usr/bin/zonex info "$dev" 2>/dev/null | sed -n 's/.*label=\([^ ]*\).*/\1/p' | head -n1 | tr 'A-F' 'a-f' || true)
    [ -n "$info_label" ] && [ "$info_label" = "$want_norm" ] && return 0
  fi
  return 1
}

log "looking for ZonexFS root UUID=$zonex_uuid"
root_dev=""
for i in 1 2 3 4 5; do
  root_dev=$(find_zonex_dev "$zonex_uuid" || true)
  [ -n "$root_dev" ] && break
  log "root device not found yet (attempt $i/5), waiting..."
  sleep 1
done

if [ -z "$root_dev" ]; then
  emergency "could not find ZonexFS partition with UUID=$zonex_uuid"
  # last resort: try /dev/vda2
  if [ -b /dev/vda2 ]; then root_dev=/dev/vda2; warn "falling back to $root_dev"; fi
fi

if [ -z "$root_dev" ]; then
  emergency "no root device available"
  exec sh
fi

log "found root device: $root_dev"

# fsck
case "$zonex_fsck" in
  off|no|0) log "zonex fsck skipped (zonex.fsck=$zonex_fsck)" ;;
  *)
    log "running zonex fsck --verify-crc --replay-wal --fix $root_dev"
    /usr/bin/zonex fsck --verify-crc --replay-wal --fix "$root_dev" > /dev/console 2>&1 || warn "zonex fsck reported issues (continuing)"
    ;;
esac

mkdir -p /newroot
log "mounting $root_dev at /newroot (zonex FUSE)"
/usr/bin/zonex mount --allow-other "$root_dev" /newroot > /dev/console 2>&1 &
ZONEX_MOUNT_PID=$!
log "zonex mount pid=$ZONEX_MOUNT_PID"

# wait for mount
mounted=0
for i in $(seq 1 50); do
  if grep -q " /newroot " /proc/mounts 2>/dev/null; then mounted=1; break; fi
  if [ -f /newroot/etc/os-release ]; then mounted=1; break; fi
  sleep 0.2
done

if [ "$mounted" -ne 1 ]; then
  emergency "ZonexFS root did not mount at /newroot"
fi

log "root mounted; moving virtual filesystems"
mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/run
mount --move /proc /newroot/proc 2>/dev/null || mount -o bind /proc /newroot/proc 2>/dev/null || true
mount --move /sys  /newroot/sys  2>/dev/null || mount -o bind /sys  /newroot/sys  2>/dev/null || true
mount --move /dev  /newroot/dev  2>/dev/null || mount -o bind /dev  /newroot/dev  2>/dev/null || true
mount --move /run  /newroot/run  2>/dev/null || mount -o bind /run  /newroot/run  2>/dev/null || true

if [ ! -x /newroot/usr/bin/zinit ]; then
  emergency "/newroot/usr/bin/zinit not found"
fi

log "switch_root -> /newroot /usr/bin/zinit"
exec switch_root /newroot /usr/bin/zinit
INIT
chmod 0755 "$INITRD_ROOT/init"

# Also provide /sbin/init symlink in initramfs for safety
ln -sf /init "$INITRD_ROOT/sbin/init"

# Build cpio.gz
INITRAMFS_OUT="$WORK/initramfs-neko.img"
( cd "$INITRD_ROOT" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "$INITRAMFS_OUT" )
echo "initramfs=$INITRAMFS_OUT"

# ---------------------------------------------------------------------------
# 8. Assemble disk image
# ---------------------------------------------------------------------------
echo "==> [8/8] Assemble GPT disk image"

# UUID for the ZonexFS root (used by both zboot and initramfs)
UUID_RAW="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c 'import uuid; print(uuid.uuid4())')"
UUID_HEX32="$(echo "$UUID_RAW" | tr -d '-' | tr 'A-F' 'a-f')"
echo "zonex.uuid=$UUID_RAW"
echo "zonex.uuid_hex32=$UUID_HEX32"
echo "$UUID_RAW" > "$DIST/root-uuid.txt"

# Copy kernel + initramfs into staging /boot (so they end up on ZonexFS root)
cp -f "$KERNEL" "$STAGING/boot/vmlinuz-linux-lts"
cp -f "$INITRAMFS_OUT" "$STAGING/boot/initramfs-neko.img"
echo "boot.kernel=/boot/vmlinuz-linux-lts ($(stat -c%s "$STAGING/boot/vmlinuz-linux-lts") bytes)"
echo "boot.initramfs=/boot/initramfs-neko.img ($(stat -c%s "$STAGING/boot/initramfs-neko.img") bytes)"

# Disk geometry
DISK_BYTES=$((DISK_SIZE_MB * 1024 * 1024))
SECTOR_SIZE=512
TOTAL_SECTORS=$((DISK_BYTES / SECTOR_SIZE))
PART2_START_SECTOR=$((PART2_START_MIB * 1024 * 1024 / SECTOR_SIZE))  # 129MiB -> 264192 sectors
# leave 1MiB at end for GPT backup
PART2_END_SECTOR=$((TOTAL_SECTORS - 2048 - 1))
PART2_SECTORS=$((PART2_END_SECTOR - PART2_START_SECTOR + 1))
PART2_BYTES=$((PART2_SECTORS * SECTOR_SIZE))
PART2_BLOCKS=$((PART2_BYTES / 4096))

echo "disk.bytes=$DISK_BYTES"
echo "part2.start_sector=$PART2_START_SECTOR"
echo "part2.sectors=$PART2_SECTORS"
echo "part2.blocks_4k=$PART2_BLOCKS"

# Create empty disk
rm -f "$OUT_IMG"
truncate -s "$DISK_BYTES" "$OUT_IMG"
parted -s "$OUT_IMG" mklabel gpt \
  mkpart ESP fat32 ${ESP_START_MIB}MiB ${ESP_END_MIB}MiB \
  mkpart NEKO_ZONEX ${PART2_START_MIB}MiB 100% \
  set 1 esp on

# ESP image
ESP_IMG="$WORK/esp.img"
ESP_BYTES=$(( (ESP_END_MIB - ESP_START_MIB) * 1024 * 1024 ))
ESP_KB=$(( ESP_BYTES / 1024 ))
rm -f "$ESP_IMG"
# mkfs.vfat -C takes size in KiB
mkfs.vfat -F 32 -n NEKOEFI -C "$ESP_IMG" "$ESP_KB" >/dev/null

# zboot config files
cat > "$WORK/zboot.conf" <<CONF
default=neko
timeout=2
CONF

cat > "$WORK/neko.conf" <<CONF
title=Neko Linux (ZonexFS + zinit)
source=zonex:UUID=$UUID_RAW
kernel=/boot/vmlinuz-linux-lts
initramfs=/boot/initramfs-neko.img
options=zonex.root=UUID=$UUID_RAW zonex.fsck=auto rdinit=/init console=ttyS0,115200 console=tty0
CONF

cat > "$WORK/neko-recovery.conf" <<CONF
title=Neko Linux (Recovery)
source=zonex:UUID=$UUID_RAW
kernel=/boot/vmlinuz-linux-lts
initramfs=/boot/initramfs-neko.img
options=zonex.root=UUID=$UUID_RAW zonex.fsck=fix rdinit=/init console=ttyS0,115200 console=tty0 single
CONF

python3 "$SCRIPT_DIR/fat32_write.py" "$ESP_IMG" \
  "$ZBOOT_EFI" '\\EFI\\BOOT\\BOOTX64.EFI' \
  "$WORK/zboot.conf" '\\EFI\\ZBOOT\\ZBOOT.CONF' \
  "$WORK/neko.conf" '\\EFI\\ZBOOT\\ENTRIES\\NEKO.CONF' \
  "$WORK/neko-recovery.conf" '\\EFI\\ZBOOT\\ENTRIES\\NEKO-RECOVERY.CONF'

# Write ESP into disk
dd if="$ESP_IMG" of="$OUT_IMG" bs=$SECTOR_SIZE seek=$((ESP_START_MIB * 1024 * 1024 / SECTOR_SIZE)) conv=notrunc status=none

# Create and populate ZonexFS partition image
ZONEX_IMG="$WORK/zonex-root.img"
rm -f "$ZONEX_IMG"
echo "formatting zonex partition image: blocks=$PART2_BLOCKS label=$UUID_HEX32"
"$ZONEX_BIN" mkfs "$ZONEX_IMG" --label "$UUID_HEX32" --size-blocks "$PART2_BLOCKS"

# Populate ZonexFS from staging
"$POPULATE_BIN" "$ZONEX_IMG" "$STAGING"

# Write ZonexFS partition into disk
dd if="$ZONEX_IMG" of="$OUT_IMG" bs=$SECTOR_SIZE seek="$PART2_START_SECTOR" conv=notrunc status=none

sync

echo ""
echo "==> Neko Linux image ready"
echo "image=$OUT_IMG"
echo "uuid=$UUID_RAW"
echo "esp_start_mib=$ESP_START_MIB esp_end_mib=$ESP_END_MIB"
echo "root_part_start_sector=$PART2_START_SECTOR"
echo "serial_console=ttyS0,115200"
echo "login=root (no password)"
echo ""
echo "Run in QEMU:"
echo "  ./scripts/run_qemu.sh"
echo "Write to USB (DANGEROUS - replace /dev/sdX):"
echo "  sudo dd if=\"$OUT_IMG\" of=/dev/sdX bs=4M conv=fsync status=progress"
