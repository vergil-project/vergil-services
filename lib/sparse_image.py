# lib/sparse_image.py - the sparse hash and the sparse copy of a data disk's image, for
# lib/snapshot.sh. Run as `python3 -I sparse_image.py hash FILE` or
# `python3 -I sparse_image.py copy SRC DST`, under the managed Python, with the standard
# library only.
#
# Both read only the allocated extents of the image, found with os.SEEK_DATA. A 256 GiB sparse
# image holding a few hundred MiB of data is therefore read as those few hundred MiB, not as its
# full logical size; the holes are never read, so they cost no time and no I/O.
#
# The hash is canonical and layout-independent. It is a SHA-256 over:
#   b"size=%d\n" % file_size
# then, for each absolute-aligned WINDOW-byte window (window i covers [i * WINDOW,
# min((i + 1) * WINDOW, size))) that is not entirely zero:
#   8-byte big-endian window index, 8-byte big-endian window length, then the window's bytes.
# Two files hash equal exactly when they have the same size and the same bytes, whatever their
# extents are: a hole and a run of zeros are both zero windows, so both are skipped.
#
# Output of both subcommands: one line, "<64 hex> <data bytes read>", on stdout. Exit 0 on
# success. Any error: a message on stderr and exit 1, never a partial answer.

import errno
import hashlib
import os
import stat
import struct
import sys

WINDOW = 1 << 20  # the canonical hash's window: 1 MiB, absolute-aligned
COPY_BLOCK = 4096  # the copy writes only the non-zero blocks of a data window, so its holes stay holes

USAGE = "usage: sparse_image.py hash FILE | sparse_image.py copy SRC DST"


class SparseImageError(Exception):
    """A failure the caller must see: printed on stderr, exit status 1."""


def _require_seek_data() -> None:
    # No fallback to a full read: without SEEK_DATA the extents cannot be found, so refuse.
    if not hasattr(os, "SEEK_DATA"):
        raise SparseImageError(
            "this Python has no os.SEEK_DATA, so the image's data extents cannot be found; "
            "refusing to read every byte instead"
        )


def _regular_size(fd: int, path: str) -> int:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        raise SparseImageError(f"{path} is not a regular file")
    return st.st_size


def _data_windows(fd: int, size: int):
    """Yield the index of every window that overlaps a data extent, in ascending order."""
    index = 0
    while index * WINDOW < size:
        try:
            data_at = os.lseek(fd, index * WINDOW, os.SEEK_DATA)
        except OSError as exc:
            if exc.errno == errno.ENXIO:
                return  # no data at or after this offset
            raise SparseImageError(f"lseek SEEK_DATA failed: {exc}") from exc
        if data_at >= size:
            return
        index = data_at // WINDOW
        yield index
        index += 1


def _read_window(fd: int, index: int, size: int) -> bytes:
    start = index * WINDOW
    length = min(WINDOW, size - start)
    data = os.pread(fd, length, start)  # a hole reads as zeros
    if len(data) != length:
        raise SparseImageError(
            f"short read at offset {start}: {len(data)} of {length} bytes; the image changed while it was read"
        )
    return data


def _write_blocks(fd: int, data: bytes, start: int) -> None:
    for at in range(0, len(data), COPY_BLOCK):
        block = data[at : at + COPY_BLOCK]
        if block.count(0) == len(block):
            continue  # a zero block stays a hole in the copy
        written = os.pwrite(fd, block, start + at)
        if written != len(block):
            raise SparseImageError(f"short write at offset {start + at}: {written} of {len(block)} bytes")


def _scan(src_fd: int, size: int, dst_fd: int | None = None) -> tuple[str, int]:
    """Hash the image canonically and, with dst_fd, write its non-zero data into it.

    Returns the hash and the number of data bytes read from the source."""
    digest = hashlib.sha256(b"size=%d\n" % size)
    data_read = 0
    for index in _data_windows(src_fd, size):
        data = _read_window(src_fd, index, size)
        data_read += len(data)
        if data.count(0) == len(data):
            continue
        digest.update(struct.pack(">QQ", index, len(data)))
        digest.update(data)
        if dst_fd is not None:
            _write_blocks(dst_fd, data, index * WINDOW)
    return digest.hexdigest(), data_read


def cmd_hash(path: str) -> tuple[str, int]:
    _require_seek_data()
    fd = os.open(path, os.O_RDONLY)
    try:
        size = _regular_size(fd, path)
        return _scan(fd, size)
    finally:
        os.close(fd)


def cmd_copy(src: str, dst: str) -> tuple[str, int]:
    _require_seek_data()
    src_fd = os.open(src, os.O_RDONLY)
    try:
        size = _regular_size(src_fd, src)
        try:
            dst_fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError as exc:
            raise SparseImageError(f"{dst} already exists; the copy writes only into a new file") from exc
        try:
            result = _scan(src_fd, size, dst_fd)
            os.ftruncate(dst_fd, size)  # a trailing hole keeps the copy's size equal to the source's
            os.fsync(dst_fd)
        finally:
            os.close(dst_fd)
        return result
    finally:
        os.close(src_fd)


def main(argv: list[str]) -> int:
    try:
        if len(argv) == 2 and argv[0] == "hash":
            digest, data_read = cmd_hash(argv[1])
        elif len(argv) == 3 and argv[0] == "copy":
            digest, data_read = cmd_copy(argv[1], argv[2])
        else:
            raise SparseImageError(USAGE)
    except (OSError, SparseImageError) as exc:
        print(f"services: sparse_image: {exc}", file=sys.stderr)
        return 1
    print(f"{digest} {data_read}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
