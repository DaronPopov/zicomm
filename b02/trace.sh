#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/b02" "$tmp/bun"
cp -r ../src ../include ../build.zig* "$tmp"
cp ../bun/index.ts ../bun/framing.ts ../bun/signatures.ts "$tmp/bun/"
cp native.ts reference.ts measure.ts bridge.c build.sh trace.ts "$tmp/b02/"
cd "$tmp"
sed -i '/@memcpy(encoded/a\    @import("std").debug.print("encode {d}\\n", .{value.payload.len});' src/codec/root.zig
sed -i '/@memcpy(self.storage/a\        @import("std").debug.print("receive {d}\\n", .{take});' src/frame/root.zig
sed -i '/if(len)c.memcpy/a\ console.error("export",Number(len))' bun/index.ts
sed -i '2i #include <stdio.h>' b02/bridge.c
sed -i '/memcpy(dest/i\ fprintf(stderr,"wire %zu\\n",h->m.bytes.len);
 /if(h->f.payload.len)memcpy/i\ fprintf(stderr,"read %zu\\n",h->f.payload.len);' b02/bridge.c
for f in bun/index.ts b02/native.ts; do
 sed -i 's/^import {dlopen,/import {dlopen as original,/;1a const dlopen=(...args:any[])=>{const lib=original(...args);return {symbols:Object.fromEntries(Object.entries(lib.symbols).map(([k,f])=>[k,(...a:any[])=>{if(globalThis.counting)globalThis.calls++;return f(...a)}]))}}' "$f"
done
zig build native-library -Doptimize=ReleaseFast
cd b02
sh build.sh
bun trace.ts 2>&1
