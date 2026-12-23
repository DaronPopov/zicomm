#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
sh build.sh
bun run test
sh tests/interop.sh
sh tests/exhaustion.sh
out=$(realpath ../zig-out)
cc -std=c11 -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
  -I../include benchmarks/direct.c -L"$out/lib" -lzicomm -Wl,-rpath,'$ORIGIN/lib' -o "$out/bun-check"
ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 "$out/bun-check" check
bun build --compile tests/compiled.ts --outfile "$out/bun-external"
ZICOMM_BUN_DIR="$out/" "$out/bun-external"
bun build --compile tests/embedded.ts --outfile "$out/bun-embedded"
"$out/bun-embedded"
