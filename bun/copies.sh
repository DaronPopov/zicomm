#!/bin/sh
# Instrument only disposable source copies, never the timed library.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -r ../src ../include ../build.zig* index.ts signatures.ts "$tmp"
cd "$tmp"
sed -i '/@memcpy(encoded/a\    @import("std").debug.print("encode {d}\\n", .{value.payload.len});' src/codec/root.zig
sed -i '/@memcpy(self.storage/a\        @import("std").debug.print("receive {d}\\n", .{take});' src/frame/root.zig
sed -i '/if(len)c.memcpy/a\ console.error("export",Number(len))' index.ts
zig build native-library -Doptimize=ReleaseFast
export ZICOMM_LIB="$tmp/zig-out/lib/libzicomm.so"
bun -e '
import {encode,decode,Session} from "./index"
for(const n of [0,1,64,256,1024,4096,16384,65536]){
 const b=new Uint8Array(n)
 console.error("codec",n)
 const w=encode(1,0n,b)
 if(decode(w).payload.buffer!==w.buffer)throw Error()
 console.error("session",n)
 using s=new Session(1)
 s.open(1)
 const {wire}=s.commit(1,b)
 s.sent()
 s.feed(wire)
 if(s.accept().payload.length!==n)throw Error()
 s.settle()
}'
