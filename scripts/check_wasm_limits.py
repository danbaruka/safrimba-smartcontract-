#!/usr/bin/env python3
"""Refuse a wasm that Safrochain's wasmd would reject at upload.

wasmd 0.54 (mainnet) statically validates a contract before storing it and
rejects any function that declares more than 100 locals:

    Error during static Wasm validation: Wasm contract contains function
    with more than 100 locals

Checking before the upload turns that into an immediate build failure.

Usage: scripts/check_wasm_limits.py <file.wasm>   (exit 1 when over the limit)
"""
import sys

MAX_LOCALS = 100


def leb128(data, pos):
    result = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return result, pos


def declared_locals(data):
    """Yields (function index, declared locals) for each function body."""
    if data[:4] != b"\0asm":
        raise ValueError("not a wasm module")
    pos, imported = 8, 0
    while pos < len(data):
        section = data[pos]
        size, pos = leb128(data, pos + 1)
        end = pos + size
        if section == 2:  # imports: functions come first in the index space
            count, p = leb128(data, pos)
            for _ in range(count):
                for _ in range(2):  # module and field names
                    length, p = leb128(data, p)
                    p += length
                kind = data[p]
                p += 1
                if kind == 0:  # function: type index
                    _, p = leb128(data, p)
                    imported += 1
                elif kind in (1, 2):  # table (element type + limits) or memory (limits)
                    if kind == 1:
                        p += 1
                    flags, p = leb128(data, p)
                    _, p = leb128(data, p)
                    if flags & 1:
                        _, p = leb128(data, p)
                elif kind == 3:  # global: value type + mutability
                    p += 2
                else:
                    raise ValueError(f"unknown import kind {kind}")
        elif section == 10:  # code
            count, p = leb128(data, pos)
            for i in range(count):
                body_size, p = leb128(data, p)
                body_end = p + body_size
                groups, q = leb128(data, p)
                total = 0
                for _ in range(groups):
                    n, q = leb128(data, q)
                    total += n
                    q += 1  # value type
                yield imported + i, total
                p = body_end
        pos = end


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    with open(sys.argv[1], "rb") as handle:
        data = handle.read()
    rows = list(declared_locals(data))
    over = [(index, n) for index, n in rows if n > MAX_LOCALS]
    peak = max((n for _, n in rows), default=0)
    if over:
        for index, n in sorted(over, key=lambda row: -row[1]):
            print(f"function {index}: {n} locals (limit {MAX_LOCALS})", file=sys.stderr)
        print(
            f"{len(over)} function(s) over wasmd's limit of {MAX_LOCALS} locals: the chain "
            "would reject this upload. Build without `-C link-arg=-s` to see their names.",
            file=sys.stderr,
        )
        return 1
    print(f"wasm limits OK: {len(rows)} functions, at most {peak} locals (limit {MAX_LOCALS})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
