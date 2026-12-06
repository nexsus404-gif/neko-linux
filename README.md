# Neko Linux

**Neko Linux** — минималистичный, воспроизводимый, консольный дистрибутив на Rust-компонентах проекта Neko/Zonex.

Это не «ещё одна сборка с BusyBox». Загрузочная цепочка и базовая система здесь собраны вокруг собственных компонентов:

- **`zboot`** — UEFI-загрузчик (`#![no_std]`, `x86_64-unknown-uefi`), который читает ядро и initramfs напрямую из раздела **ZonexFS**.
- **`ZonexFS`** — журналируемая файловая система (WAL, CRC32C, CoW/extent-хранилище, снапшоты) с FUSE-драйвером и CLI.
- **`zinit`** — минималистичный PID 1 / супервизор сервисов (`epoll` + `signalfd`).
- **`flux`** — транзакционный пакетный менеджер (BLAKE3, Ed25519-подпись индекса, staging + atomic commit, хуки, откат через снапшоты ZonexFS).

Образ собирается как готовый GPT-диск с двумя разделами:

| Раздел | Тип | FS | Содержимое |
|---|---|---:|---|
| `p1` | EFI System Partition (`EF00`) | FAT32 (128 MiB) | `\EFI\BOOT\BOOTX64.EFI` (`zboot`), `zboot.conf`, entries |
| `p2` | Neko root | **ZonexFS** | `/boot/vmlinuz-linux-lts`, `/boot/initramfs-neko.img`, userland, `zinit`, `zonex`, `flux`, `/etc` |

## Структура репозитория

```text
neko-distro/
├── README.md
├── scripts/
│   ├── build_image.sh      # собирает dist/neko-linux-x86_64.img
│   ├── run_qemu.sh         # интерактивный запуск в QEMU + OVMF
│   ├── test_neko_qemu.sh   # автоматический end-to-end boot test
│   └── fat32_write.py      # запись файлов в FAT32 ESP без sudo mount
└── tools/
    └── zonex-populate/     # helper: наполнение ZonexFS-образа без FUSE mount
```

Сборка ожидает исходники компонентов рядом с этим каталогом (монорепо-раскладка):

```text
/home/nexsus/Neko linux/
├── zonex/
├── zinit/
├── zboot/
├── flux/
├── flux-repo/
└── neko-distro/   (этот проект)
```

## Зависимости (хост сборки)

- Linux x86_64
- Rust toolchain + target `x86_64-unknown-uefi` (`rustup target add x86_64-unknown-uefi`)
- `parted`, `mkfs.vfat` (dosfstools), `dd`, `python3`, `cpio`, `gzip`
- `busybox` (для initramfs и базового userland)
- `qemu-system-x86_64` + OVMF/edk2 (для запуска/теста)
- ядро Linux (`/boot/vmlinuz-linux-lts` или указать `KERNEL=...`)

> Примечание: в путях может быть пробел (`/home/nexsus/Neko linux`) — все скрипты используют корректное кавычирование.

## Сборка образа

```bash
cd "/home/nexsus/Neko linux/neko-distro"
./scripts/build_image.sh
```

Результат:

```text
dist/neko-linux-x86_64.img
dist/root-uuid.txt
```

Полезные переменные окружения:

- `KERNEL=/boot/vmlinuz-linux-lts` — явный путь к ядру хоста
- `DISK_SIZE_MB=1024` — размер образа (по умолчанию 1 GiB)
- `SKIP_BASE_SYSTEM=1` — пропустить установку `base-system` из облачного репозитория (offline/debug)

Во время сборки скрипт:

1. Собирает `zboot.efi`, `zonex/mkfs.zonex/mount.zonex`, `zinit/zctl`, `flux`.
2. Формирует staging-root с `/etc/os-release`, `passwd/group/profile`, конфигом `zinit` и сервисами (`neko-banner`, `shell-ttyS0`, `shell-tty1`).
3. Кладёт конфиг `flux` (`/etc/flux/mirrorlist`, `/etc/flux/trusted.pub`) и устанавливает мета-пакет `base-system` из `https://nexsus404-gif.github.io/flux-repo` (`flux --root <staging> sync && flux --root <staging> install --no-snapshot base-system`).
4. Собирает `initramfs-neko.img` (busybox + zonex + zinit + libs + fuse module), где `/init`:
   - монтирует `/proc`, `/sys`, `/dev`;
   - поднимает `/dev/fuse` (insmod/modprobe при необходимости);
   - ищет корневой раздел по `zonex.root=UUID=...`;
   - выполняет `zonex fsck --verify-crc --replay-wal --fix`;
   - монтирует ZonexFS в `/newroot` (`zonex mount --allow-other`);
   - переносит `/proc,/sys,/dev,/run` в `/newroot`;
   - делает `switch_root` в `/usr/bin/zinit` (фоновой FUSE-демон `zonex mount` остаётся живым).
5. Создаёт GPT-образ, FAT32 ESP, записывает `zboot` и entries, форматирует `p2` как ZonexFS и наполняет её.

## Запуск в QEMU (интерактивно)

```bash
cd "/home/nexsus/Neko linux/neko-distro"
./scripts/run_qemu.sh
```

Или вручную:

```bash
qemu-system-x86_64 \
  -enable-kvm -cpu host \
  -machine q35 -m 1024M -smp 2 \
  -display none -serial mon:stdio \
  -drive file=dist/neko-linux-x86_64.img,format=raw,if=virtio \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive if=pflash,format=raw,file=dist/OVMF_VARS.run.fd
```

Логин: `root` (без пароля).  
Выход из QEMU (serial stdio): `Ctrl-A`, затем `X`.

Полезные команды внутри Neko Linux:

```sh
zctl status
zonex info /
flux list
flux sync
flux install --no-snapshot <pkg>
neko-fetch
neko-info
zctl poweroff
```

## End-to-end тест загрузки

```bash
cd "/home/nexsus/Neko linux/neko-distro"
./scripts/test_neko_qemu.sh
```

Тест запускает образ в QEMU + OVMF и проверяет маркеры цепочки:

`OVMF/UEFI -> zboot -> Linux kernel -> initramfs (zonex mount + switch_root) -> zinit (PID 1) -> zctl status / zonex info / flux list -> poweroff`.

Логи: `dist/qemu-test-serial.log`, `dist/qemu-test.log`.

## Запись на USB-флешку (реальное железо)

**Осторожно:** команда `dd` уничтожит данные на выбранном устройстве.

1. Определите устройство флешки (`lsblk -p`), например `/dev/sdX`.
2. Убедитесь, что разделы флешки не смонтированы.
3. Запишите образ:

```bash
sudo dd if="dist/neko-linux-x86_64.img" of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

4. Загрузитесь с USB в UEFI-режиме (Secure Boot должен быть отключён для неподписанного `zboot.efi`).

На реальном ПК используйте запись/консоль на `tty1` (сервис `shell-tty1`). В QEMU по умолчанию удобен `ttyS0`.

## Как это загружается

1. **OVMF/UEFI** запускает `\EFI\BOOT\BOOTX64.EFI` (`zboot`).
2. **zboot** читает `zboot.conf` и entry, находит ZonexFS-раздел по UUID, читает `vmlinuz-linux-lts` и `initramfs-neko.img` напрямую с ZonexFS и передаёт управление ядру.
3. Ядро запускает `/init` из initramfs.
4. **initramfs** проверяет/монтирует ZonexFS (`zonex fsck` + `zonex mount --allow-other`) и делает `switch_root` в реальный root.
5. **zinit (PID 1)** поднимает сервисы: баннер `neko-fetch`, shell на `ttyS0` и `tty1`.

## Следующий этап

Графический Wayland-композитор и desktop-слой планируются как отдельные `flux`-пакеты поверх этого консольного базового образа.
