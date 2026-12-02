#!/usr/bin/env python3
"""Append an LC_LOAD_DYLIB to a Mach-O slice, in place.

Only uses existing header padding, so no segment or __LINKEDIT offsets move.
The code signature is invalidated; re-sign afterwards.
"""

import argparse
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
CPU_TYPE_ARM64 = 0x0100000C


def unpack(fmt, buf):
    """unpack_from tolerates buffers larger than the format; 3.14 unpack does not."""
    return struct.unpack_from(fmt, buf, 0)


def align8(value):
    return (value + 7) & ~7


def parse_slices(data):
    magic = unpack(">I", data[:4])[0]
    if magic in (FAT_MAGIC, FAT_MAGIC_64):
        count = unpack(">I", data[4:8])[0]
        entry = 20 if magic == FAT_MAGIC else 32
        slices = []
        for i in range(count):
            base = 8 + entry * i
            cputype, _sub, offset, size = unpack(">IIII", data[base:base + 16])
            slices.append((cputype, offset, size))
        return slices
    if unpack("<I", data[:4])[0] == MH_MAGIC_64:
        return [(CPU_TYPE_ARM64, 0, len(data))]
    raise SystemExit("not a 64-bit Mach-O file")


def slice_info(data, offset, size, wanted):
    header = data[offset:offset + 32]
    magic, cputype, _sub, _filetype, ncmds, sizeofcmds = unpack("<IiIIII", header)
    if magic != MH_MAGIC_64:
        return None

    cursor = offset + 32
    end = cursor + sizeofcmds
    first_data = None
    existing = []

    for _ in range(ncmds):
        cmd, cmdsize = unpack("<II", data[cursor:cursor + 8])
        if cmdsize < 8:
            raise SystemExit("malformed load command")

        if cmd == LC_SEGMENT_64:
            nsects = unpack("<I", data[cursor + 64:cursor + 68])[0]
            sect = cursor + 72
            for _ in range(nsects):
                smagic = data[sect:sect + 16].rstrip(b"\0")
                segname = data[sect + 16:sect + 32].rstrip(b"\0")
                ssize = unpack("<Q", data[sect + 40:sect + 48])[0]
                soff = unpack("<I", data[sect + 48:sect + 52])[0]
                if soff and ssize:
                    if first_data is None or soff < first_data:
                        first_data = soff
                del smagic, segname
                sect += 80

        if cmd in (LC_LOAD_DYLIB, 0x18):  # LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB
            name_off = unpack("<I", data[cursor + 8:cursor + 12])[0]
            raw = data[cursor + name_off:cursor + cmdsize]
            existing.append(raw.split(b"\0", 1)[0].decode("utf-8", "replace"))

        cursor += cmdsize

    if first_data is None:
        raise SystemExit("could not find first section offset")

    # first_data is slice-relative; end includes the slice offset in the file.
    free = first_data - (end - offset)
    need = align8(24 + len(wanted) + 1)

    return {
        "offset": offset,
        "size": size,
        "cputype": cputype,
        "ncmds": ncmds,
        "sizeofcmds": sizeofcmds,
        "end": end,
        "free": free,
        "need": need,
        "existing": existing,
    }


def patch(data, info, name):
    out = bytearray(data)
    end = info["end"]
    need = info["need"]

    command = struct.pack("<IIIIII", LC_LOAD_DYLIB, need, 24, 0, 0, 0)
    payload = command + name.encode() + b"\0"
    payload += b"\0" * (need - len(payload))
    out[end:end + need] = payload

    struct.pack_into("<I", out, info["offset"] + 16, info["ncmds"] + 1)
    struct.pack_into("<I", out, info["offset"] + 20, info["sizeofcmds"] + need)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("dylib", help="install name, e.g. @rpath/libFoo.dylib")
    parser.add_argument("--arch", default="arm64", choices=["arm64", "x86_64"])
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--output")
    args = parser.parse_args()

    wanted_cpu = CPU_TYPE_ARM64 if args.arch == "arm64" else 0x01000007

    with open(args.binary, "rb") as handle:
        data = handle.read()

    patched = data
    touched = 0

    for cputype, offset, size in parse_slices(data):
        if cputype != wanted_cpu:
            continue

        info = slice_info(data, offset, size, args.dylib)
        if info is None:
            continue

        if args.dylib in info["existing"]:
            print(f"{args.binary}: already links {args.dylib}")
            return 0

        print(f"slice {args.arch}: padding {info['free']} bytes, need {info['need']} bytes")
        if info["free"] < info["need"]:
            raise SystemExit("not enough header padding; aborting without changes")

        patched = patch(patched, info, args.dylib)
        touched += 1

    if touched == 0:
        raise SystemExit(f"no {args.arch} slice found in {args.binary}")

    if args.dry_run:
        print("dry run: no changes written")
        return 0

    destination = args.output or args.binary
    with open(destination, "wb") as handle:
        handle.write(patched)
    print(f"patched {destination}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
