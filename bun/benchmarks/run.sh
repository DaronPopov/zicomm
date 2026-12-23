#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
sh build.sh
out=$(mktemp -d "$(realpath ../zig-out)/bench.XXXXXX")
echo "$out"
cc -O3 -shared -fPIC -I../include benchmarks/cost.c -o ../zig-out/bun-cost.so
cc -O3 -std=c11 -Wall -Wextra -Werror -I../include benchmarks/direct.c \
  -L../zig-out/lib -lzicomm -Wl,-rpath,'$ORIGIN/lib' -o ../zig-out/bun-direct
../zig-out/bun-direct >"$out/direct.csv"
for name in cost measure tcp paired queued workers soak; do
  bun "benchmarks/$name.ts" >"$out/$name.csv"
done
if [ -x ../.venv/bin/python ]; then
  for n in 0 1 64 256 1024 4096 16384 65536; do
    count=30000
    if [ "$n" -ge 16384 ]; then count=3000; fi
    for mode in codec session; do
      "$(realpath ..)/.venv/bin/python" benchmarks/python.py "$mode" "$n" "$count"
    done
  done >"$out/python.csv"
fi
python3 benchmarks/summarize.py "$out"
