#!/bin/sh
set -eu
cd "$(dirname "$0")"
OUT=${OUT:-$(realpath ../zig-out)}; export OUT
sh build.sh
bun test.ts
bun failure.ts
sh peers.sh
sh direct.sh
sh exhaust.sh
sh trace.sh
bun build --compile smoke.ts --outfile ../zig-out/b02-smoke
B02_DIR="$(realpath ../zig-out)/" ../zig-out/b02-smoke
