#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -r ../src ../include ../build.zig* "$tmp"
cd "$tmp"
sed -i 's/: ?u64 = 0,/: ?u64 = 0xffffffffffffffff,/' src/stream/data.zig
zig build native-library -Doptimize=ReleaseFast
cd - >/dev/null
LD_LIBRARY_PATH="$tmp/zig-out/lib" ZICOMM_LIB="$tmp/zig-out/lib/libzicomm.so" bun -e '
import {Native} from "./index"
import assert from "node:assert/strict"
using s=new Native(1)
const rows=new BigUint64Array([1n,0n,0n,0n,1n,0n,0n,0n]),progress=new Uint32Array(4)
const status=Native.run(s,3,2,1,new Uint8Array(2),new Uint8Array(),rows,progress)
console.log(status,[...progress],rows[1])
assert.equal(rows[1],0xffffffffffffffffn)
assert.equal(progress[0],1)
assert.equal(progress[2],1)
assert.equal(progress[3],1)
assert.equal(status,15);assert.equal(progress[1],2)
using tx=new Native(1)
assert.throws(()=>tx.queue(new Uint8Array(0),new Uint32Array([1,0,0,1,0,0]),2,48),/15/)
assert.deepEqual([...tx.outbound.slice(0,4)],[24,1,0xffffffff,0xffffffff])
assert.throws(()=>tx.queue(new Uint8Array(0),new Uint32Array(3),1,24))
'
