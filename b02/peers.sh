#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d ../zig-out/peer.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
sed "s|from \"./index\"|from \"$PWD/peer\"|" ../bun/tcp.ts > "$tmp/tcp.ts"
sed "s|../zig-out/native|$PWD/../zig-out/native|" ../bun/interop.py > "$tmp/interop.py"
py="$(realpath ..)/.venv/bin/python"
cd "$tmp"
"$py" interop.py
