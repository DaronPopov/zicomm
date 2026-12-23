#!/bin/sh
set -eu
cd "$(dirname "$0")"
cc -std=c11 -Wall -Wextra -Werror -O3 -fPIC -shared -I../include bridge.c -L../zig-out/lib -lzicomm -Wl,-rpath,'$ORIGIN/lib' -o ../zig-out/b02.so
