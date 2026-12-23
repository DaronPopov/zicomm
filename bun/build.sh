#!/bin/sh
set -eu
cd "$(dirname "$0")"/..
pack=false
if [ "${1-}" = --pack ]; then
  pack=true
  set -- -Dcpu=baseline -Dstrip=true
fi
(cd bun && python3 signatures.py | cmp - signatures.ts)
cc -std=c11 -Iinclude -fsyntax-only bun/layout.c
zig build native-library -Doptimize=ReleaseFast "$@"
prefix=zig-out
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix|-p) prefix=$2; shift ;;
  esac
  shift
done
cc -std=c11 -Wall -Wextra -Werror -O3 -fPIC -shared -Iinclude bun/bridge.c \
  -L"$prefix/lib" -lzicomm -Wl,-rpath,'$ORIGIN' -o "$prefix/lib/zicomm-bun.so"

if "$pack"; then
  out=dist/bun
  mkdir -p "$out/lib"
  cp -L "$prefix/lib/libzicomm.so.1" "$prefix/lib/zicomm-bun.so" "$out/lib/"
  cp LICENSE bun/index.ts bun/abi.ts bun/native.ts bun/signatures.ts "$out/"
  tsc --strict --target esnext --module preserve --types bun --typeRoots bun/node_modules/@types \
    --skipLibCheck --declaration --emitDeclarationOnly --outDir "$out" bun/index.ts
  bun -e 'const {scripts, devDependencies, ...pkg}=require("./bun/package.json");
    pkg.types="./index.d.ts";
    pkg.exports={types:pkg.types,default:"./index.ts"};
    pkg.files=["*.ts","lib/*.so","lib/*.so.1","LICENSE"];
    await Bun.write("dist/bun/package.json",JSON.stringify(pkg,null,2))'
  (cd "$out" && bun pm pack --destination ..)
fi
