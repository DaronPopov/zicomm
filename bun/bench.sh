#!/bin/sh
set -eu
sh native.sh
echo 'runtime,work,bytes,N,elapsed_ns,p50_ns,p95_ns,p99_ns,cpu_pct,peak_KiB,lag_ns'
../zig-out/native 0 0 200000
bun bench.ts version 0 200000
for n in 0 1 64 256 1024 4096 16384 65536; do
 N=30000
 if [ "$n" -ge 16384 ]; then N=3000; fi
 ../zig-out/native 1 "$n" "$N"
 ../zig-out/native 2 "$n" "$N"
 for w in codec session; do
  bun bench.ts "$w" "$n" "$N"
  "$(realpath ..)/.venv/bin/python" bench.py "$w" "$n" "$N"
 done
 bun bench.ts ts "$n" "$N"
 for w in raw tcp ts-tcp; do bun loop.ts "$w" "$n" 2000; done
done
