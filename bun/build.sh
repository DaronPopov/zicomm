#!/bin/sh
set -eu
cd "$(dirname "$0")"/..
(cd bun && python3 signatures.py | cmp - signatures.ts)
cc -std=c11 -Iinclude -fsyntax-only bun/layout.c
zig build native-library -Doptimize=ReleaseFast "$@"
prefix=zig-out
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix|-p) prefix=$2; shift ;;
  esac
  shift
done
cc -std=c11 -Wall -Wextra -Werror -O3 -fPIC -shared -Iinclude bun/bridge.c \
  -L"$prefix/lib" -lzicomm -Wl,-rpath,'$ORIGIN' -o "$prefix/lib/zicomm-bun.so"
