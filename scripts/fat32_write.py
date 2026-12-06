#!/usr/bin/env python3
"""Minimal FAT32 image writer for Neko Linux builds.

Writes files into an existing FAT32 filesystem image without mounting it.
Supports short 8.3 names and long file names (LFN) for simple paths.

Usage:
    fat32_write.py IMAGE SRC DEST [SRC DEST ...]
"""

import os
import struct
import sys


def u16(buf, off):
    return struct.unpack_from("<H", buf, off)[0]


def u32(buf, off):
    return struct.unpack_from("<I", buf, off)[0]


def is_83(name):
    parts = name.upper().split(".")
    if len(parts) not in (1, 2):
        return False
    base = parts[0]
    ext = parts[1] if len(parts) == 2 else ""
    return bool(base) and len(base) <= 8 and len(ext) <= 3


def short_name(name):
    if name in (".", ".."):
        return name.ljust(11)
    upper = name.upper()
    if is_83(upper):
        parts = upper.split(".")
        base = parts[0]
        ext = parts[1] if len(parts) == 2 else ""
        return base.ljust(8) + ext.ljust(3)
    if "." in upper:
        stem, ext = upper.rsplit(".", 1)
        ext = "".join(c for c in ext if c.isalnum())[:3]
    else:
        stem, ext = upper, ""
    stem = "".join(c for c in stem if c.isalnum())[:6]
    if not stem:
        stem = "NEKO"
    alias = (stem + "~1").ljust(8) + ext.ljust(3)
    return alias


def lfn_checksum(alias11):
    value = 0
    for c in alias11:
        value = (((value & 1) << 7) + (value >> 1) + c) & 0xFF
    return value


def lfn_entries(name, alias11):
    count = (len(name) + 12) // 13
    entries = []
    checksum = lfn_checksum(alias11)

    def fill(e, off, n, chunk, start):
        for i in range(n):
            idx = start + i
            if idx < len(chunk):
                value = ord(chunk[idx])
            elif idx == len(chunk):
                value = 0
            else:
                value = 0xFFFF
            e[off + 2 * i:off + 2 * i + 2] = struct.pack("<H", value)

    for seq in range(count, 0, -1):
        chunk = name[(seq - 1) * 13:seq * 13]
        e = bytearray(32)
        e[0] = seq | (0x40 if seq == count else 0)
        e[11] = 0x0F
        e[12] = 0
        e[13] = checksum
        fill(e, 1, 5, chunk, 0)
        fill(e, 14, 6, chunk, 5)
        fill(e, 28, 2, chunk, 11)
        entries.append(bytes(e))
    return entries


class Fat32:
    FREE = 0x0FFFFFFF
    EOC = 0x0FFFFFFF

    def __init__(self, path):
        self.path = path
        self.f = open(path, "r+b")
        bs = self.f.read(512)
        if bs[510:512] != b"\x55\xaa":
            raise ValueError("not a FAT32 boot sector")
        self.bps = u16(bs, 11)
        self.spc = bs[13]
        self.reserved = u16(bs, 14)
        self.nfats = bs[16]
        self.fatsize = u32(bs, 36)
        self.root = u32(bs, 44)
        self.fsinfo = u16(bs, 48)
        self.cluster_bytes = self.bps * self.spc
        self.data_off = (self.reserved + self.nfats * self.fatsize) * self.bps
        self.fat_off = self.reserved * self.bps
        self.f.seek(self.fat_off)
        self.fat = bytearray(self.f.read(self.fatsize * self.bps))
        if len(self.fat) < self.fatsize * self.bps:
            raise ValueError("truncated FAT")

    def get(self, cluster):
        return u32(self.fat, cluster * 4) & 0x0FFFFFFF

    def set(self, cluster, value):
        struct.pack_into("<I", self.fat, cluster * 4, value & 0x0FFFFFFF)

    def alloc(self):
        for cluster in range(2, len(self.fat) // 4):
            if self.get(cluster) == 0:
                self.set(cluster, self.EOC)
                return cluster
        raise ValueError("FAT32 image full")

    def cluster_off(self, cluster):
        return self.data_off + (cluster - 2) * self.cluster_bytes

    def read_cluster(self, cluster):
        self.f.seek(self.cluster_off(cluster))
        return bytearray(self.f.read(self.cluster_bytes))

    def write_cluster(self, cluster, data):
        if len(data) > self.cluster_bytes:
            raise ValueError("cluster overflow")
        self.f.seek(self.cluster_off(cluster))
        self.f.write(data.ljust(self.cluster_bytes, b"\0"))

    def chain(self, first):
        seen = set()
        while first >= 2 and first not in seen:
            seen.add(first)
            yield first
            first = self.get(first)
            if first >= 0x0FFFFFF8:
                break

    def entries(self, cluster):
        for cl in self.chain(cluster):
            data = self.read_cluster(cl)
            for off in range(0, len(data), 32):
                entry = data[off:off + 32]
                if entry[0] == 0x00:
                    return
                if entry[0] == 0xE5 or entry[11] & 0x08 or entry[11] == 0x0F:
                    continue
                yield cl, off, entry

    def make_entry(self, name, attr, cluster, size):
        e = bytearray(32)
        if name == ".":
            e[0:11] = b".          "
        elif name == "..":
            e[0:11] = b"..         "
        else:
            e[0:11] = short_name(name).encode("ascii")
        e[11] = attr
        e[20:22] = struct.pack("<H", cluster >> 16)
        e[26:28] = struct.pack("<H", cluster & 0xFFFF)
        e[28:32] = struct.pack("<I", 0 if (attr & 0x10) else size)
        return bytes(e)

    def add_entry(self, dir_cluster, name, attr, cluster, size):
        last = dir_cluster
        for cl, _, _ in self.entries(dir_cluster):
            last = cl
        alias = short_name(name).encode("ascii")
        lfns = [] if is_83(name.upper()) or name in (".", "..") else lfn_entries(name, alias)
        needed = len(lfns) + 1
        data = self.read_cluster(last)
        for off in range(0, len(data) - 32 * needed + 1, 32):
            if all(data[off + 32 * i] in (0x00, 0xE5) for i in range(needed)):
                payload = b"".join(lfns) + self.make_entry(name, attr, cluster, size)
                data[off:off + 32 * needed] = payload
                self.write_cluster(last, data)
                return
        new_cluster = self.alloc()
        self.set(last, new_cluster)
        data = bytearray(self.cluster_bytes)
        payload = b"".join(lfns) + self.make_entry(name, attr, cluster, size)
        data[0:len(payload)] = payload
        self.write_cluster(new_cluster, data)

    def find_entry(self, dir_cluster, name):
        wanted = short_name(name).encode("ascii")
        for _, _, entry in self.entries(dir_cluster):
            if entry[0:11] == wanted:
                return struct.unpack_from("<H", entry, 26)[0] | (struct.unpack_from("<H", entry, 20)[0] << 16)
        return None

    def mkdir(self, parent, name):
        existing = self.find_entry(parent, name)
        if existing is not None:
            return existing
        cluster = self.alloc()
        self.write_cluster(cluster, bytes(self.cluster_bytes))
        self.add_entry(parent, name, 0x10, cluster, 0)
        data = bytearray(self.cluster_bytes)
        data[0:32] = self.make_entry(".", 0x10, cluster, 0)
        data[32:64] = self.make_entry("..", 0x10, 0 if parent == self.root else parent, 0)
        self.write_cluster(cluster, data)
        return cluster

    def write_file(self, dest, src_path):
        parts = [p for p in dest.replace("/", "\\").split("\\") if p]
        if not parts:
            raise ValueError("empty destination")
        current = self.root
        for part in parts[:-1]:
            current = self.mkdir(current, part)
        name = parts[-1]
        with open(src_path, "rb") as src:
            data = src.read()
        chunks = [data[i:i + self.cluster_bytes] for i in range(0, len(data), self.cluster_bytes)] or [b""]
        clusters = [self.alloc() for _ in chunks]
        for cluster, chunk in zip(clusters, chunks):
            self.write_cluster(cluster, chunk)
        for i, cluster in enumerate(clusters):
            self.set(cluster, clusters[i + 1] if i + 1 < len(clusters) else self.EOC)
        existing = self.find_entry(current, name)
        if existing is None:
            self.add_entry(current, name, 0x20, clusters[0], len(data))
        else:
            for cl in self.chain(existing):
                self.set(cl, 0)
            for cl, off, entry in self.entries(current):
                if entry[0:11] == short_name(name).encode("ascii"):
                    raw = self.read_cluster(cl)
                    raw[off] = 0xE5
                    self.write_cluster(cl, raw)
                    break
            self.add_entry(current, name, 0x20, clusters[0], len(data))

    def flush(self):
        fat_bytes = bytes(self.fat)
        for i in range(self.nfats):
            self.f.seek(self.fat_off + i * self.fatsize * self.bps)
            self.f.write(fat_bytes)
        total = (os.path.getsize(self.path) - self.data_off) // self.cluster_bytes
        used = sum(1 for c in range(2, total + 2) if self.get(c) != 0)
        fsinfo_off = self.fsinfo * self.bps
        if fsinfo_off >= 512:
            self.f.seek(fsinfo_off + 488)
            self.f.write(struct.pack("<I", max(0, total - used)))
            self.f.seek(fsinfo_off + 492)
            self.f.write(struct.pack("<I", 2))
        self.f.flush()
        self.f.close()


def main():
    if len(sys.argv) < 4 or (len(sys.argv) - 2) % 2 != 0:
        print(__doc__, file=sys.stderr)
        return 2
    fs = Fat32(sys.argv[1])
    args = sys.argv[2:]
    for i in range(0, len(args), 2):
        fs.write_file(args[i + 1], args[i])
        print("fat32_write: {} -> {}".format(args[i], args[i + 1]))
    fs.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
