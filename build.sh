#!/bin/sh
set -eu
TARGET="${1:-x86_64-linux-musl}"
OUT="${2:-imux}"
zig build-exe main.zig -lc -O ReleaseSmall -target "$TARGET" -femit-bin="$OUT" -j2
if [ "$OUT" = "imux" ]; then
    cp -f imux skimux
    chmod 755 imux skimux
fi
