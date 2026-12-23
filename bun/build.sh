#!/bin/sh
set -eu
cd "$(dirname "$0")"/..
(cd bun && python3 generate.py | cmp - signatures.ts)
cc -std=c11 -Iinclude -fsyntax-only bun/layout.c
zig build native-library -Doptimize=ReleaseFast "$@"
