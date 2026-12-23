#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cc -std=c11 -Wall -Wextra -Werror -O2 -I../include tests/receiver.c \
  -L../zig-out/lib -lzicomm -Wl,-rpath,'$ORIGIN/lib' -o ../zig-out/bun-receiver
"${PYTHON:-$(realpath ..)/.venv/bin/python}" tests/interop.py
