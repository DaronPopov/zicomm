#!/bin/sh
set -eu
cd "$(dirname "$0")"/..
cc -std=c11 -Iinclude -fsyntax-only bun/layout.c
zig build native-library -Doptimize=ReleaseFast "$@"
