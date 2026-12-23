#!/bin/sh
set -eu
cd "$(dirname "$0")"
build(){
 cc -std=c11 -Wall -Wextra -Werror -I../include "$@" direct.c -L../zig-out/lib -lzicomm -Wl,-rpath,'$ORIGIN/lib' -o ../zig-out/b02-direct
}
build -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer
ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 ../zig-out/b02-direct check
build -O3
../zig-out/b02-direct >"${OUT:-.}/direct.csv"
