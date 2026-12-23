#!/bin/sh
# Hold the B01 timing loop, sample counts and TS control fixed.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d ../zig-out/matched.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
sed -e "s|from \"./index\"|from \"$PWD/../bun/index\"|" \
    -e "s|from \"./framing\"|from \"$PWD/../bun/framing\"|" \
    -e "1i import {Codec} from \"$PWD/native\"" \
    -e '/const p=new Uint8Array/a const reuse=new Codec(),out=new Uint8Array(len+24)' \
    -e '/const seq=BigInt(j)/a\  if(mode==="reuse"){reuse.encode(1,seq,p,out);if(reuse.decode(out)!==seq||reuse.length!==len)throw Error();return}' \
    ../bun/bench.ts >"$tmp/bench.ts"
echo 'runtime,work,bytes,N,elapsed_ns,p50_ns,p95_ns,p99_ns,cpu_pct,peak_KiB,lag_ns'
for n in 64 65536; do
 N=30000
 if [ "$n" = 65536 ]; then N=3000; fi
 for mode in codec ts reuse; do bun "$tmp/bench.ts" "$mode" "$n" "$N"; done
done
