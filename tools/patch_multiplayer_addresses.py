#!/usr/bin/env python3
"""Fix how the game finds, sends and reads IPv4 addresses for online rooms.

Run before s3e_data.py reencrypt: these patches change the hashed S3E code.

1. The game finds its own address by looking up dnsr4.sbcglobal.net, which no
   longer exists, so rooms publish 127.0.0.1. Use the address the Android
   release uses instead. No packet is sent to it.
2. s3eInetPton reports the size of a sockaddr, but the parser of a guest's
   address compares it with the size of an IPv4 address and takes every guest
   for IPv6. A host therefore never contacts its guest.
3. A guest sends its IPv4 addresses with the bytes in reverse order.
"""

import argparse
import struct
from pathlib import Path

S3E_IMAGE_BASE = 0x4A000000
S3E_CODE_OFFSET = 0xF4000
S3E_CODE_SIZE = 0x4C4000

SET_INET_ADDRESS = 0x4A31DFB0
# Zero padding between the end of the S3E code and the end of its section.
CODE_CAVE = 0x4A4C3800


def branch(source: int, target: int, link: bool) -> bytes:
    offset = target - source
    if offset % 4 or not -0x8000000 <= offset < 0x8000000:
        raise ValueError("branch target out of range")
    return struct.pack("<I", (0x94000000 if link else 0x14000000) | (offset >> 2 & 0x3FFFFFF))


SWAP_IPV4_AND_SET = struct.pack(
    "<5I",
    0x39400023,  # ldrb w3, [x1]      ; is IPv6
    0x35000083,  # cbnz w3, done
    0xB9400423,  # ldr  w3, [x1, #4]
    0x5AC00863,  # rev  w3, w3
    0xB9000423,  # str  w3, [x1, #4]
) + branch(CODE_CAVE + 20, SET_INET_ADDRESS, link=False)  # done:

PATCHES = [
    (0x4A47F317, b"dnsr4.sbcglobal.net\0", b"99.99.99.99".ljust(20, b"\0")),
    (0x4A1D8050, bytes.fromhex("1f100071"), bytes.fromhex("1f400071")),  # cmp w0, #16
    (CODE_CAVE, bytes(len(SWAP_IPV4_AND_SET)), SWAP_IPV4_AND_SET),
] + [
    (site, branch(site, SET_INET_ADDRESS, link=True), branch(site, CODE_CAVE, link=True))
    for site in (0x4A1D81D4, 0x4A1D8240)
]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("binary", type=Path, help="thin arm64 executable")
    arguments = parser.parse_args()

    contents = bytearray(arguments.binary.read_bytes())
    for address, expected, replacement in PATCHES:
        offset = address - S3E_IMAGE_BASE + S3E_CODE_OFFSET
        assert S3E_CODE_OFFSET <= offset and offset + len(expected) <= S3E_CODE_OFFSET + S3E_CODE_SIZE
        assert len(expected) == len(replacement)
        actual = bytes(contents[offset : offset + len(expected)])
        if actual != expected:
            raise SystemExit(
                f"unexpected bytes at {address:#x}: got {actual.hex()}, expected {expected.hex()}"
            )
    for address, _, replacement in PATCHES:
        offset = address - S3E_IMAGE_BASE + S3E_CODE_OFFSET
        contents[offset : offset + len(replacement)] = replacement
    arguments.binary.write_bytes(contents)
    print(f"patched {len(PATCHES)} multiplayer address sites")


if __name__ == "__main__":
    main()
