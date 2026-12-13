#!/bin/sh
set -eu
exec zig build-exe main.zig -lc -O ReleaseSmall -target "${1:-x86_64-linux-musl}" -femit-bin=skimux -j2
