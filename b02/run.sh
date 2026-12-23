#!/bin/sh
set -eu
cd "$(dirname "$0")"
test "$(bun --revision)" = "1.5.0+9749a871a"
test "$(zig version)" = 0.16.0
mkdir -p ../zig-out
OUT=$(mktemp -d "$(realpath ../zig-out)/repeat.XXXXXX")
export OUT
echo "$OUT"
unset ZICOMM_LIB B02_DIR
(
 cd ..
 git diff --exit-code bea473c -- bun src include tests build.zig
 zig build test abi-test --summary all
 cd bun
 sh build.sh
 bun run test
 bun run interop
 sh bench.sh >"$OUT/control.csv"
 python3 summary.py "$OUT/control.csv" >"$OUT/control-summary.csv"
 sh copies.sh
 sh package.sh
 sh embed.sh
 for i in 1 2 3; do
  bun bench.ts ts 64 30000
  bun loop.ts raw 64 2000
 done > "$OUT/drift.csv"
) >"$OUT/regression.log" 2>&1
sh verify.sh >"$OUT/verify.log" 2>&1
sh matched.sh >"$OUT/matched.csv"
for script in cost measure tcp paired queued workers soak; do
 file=$script
 if [ "$script" = measure ]; then file=matrix; fi
 bun "$script.ts" >"$OUT/$file.csv"
done
script="$PWD/summarize.py"
(cd "$OUT" && python3 "$script")
