#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
for i in 1 2; do
 sh build.sh --cache-dir "$out/cache$i" --global-cache-dir "$out/global$i" --prefix "$out/p$i"
 cp "$out/p$i/lib/libzicomm.so" "$out/p$i/libzicomm.so"
 bun build --compile smoke.ts --outfile "$out/p$i/probe"
 (cd "$out/p$i"; sha256sum probe libzicomm.so; stat -c '%n %s' probe libzicomm.so)
done
cmp "$out/p1/libzicomm.so" "$out/p2/libzicomm.so" || echo "debug-bearing objects differ"
for i in 1 2; do strip "$out/p$i/libzicomm.so"; sha256sum "$out/p$i/libzicomm.so"; done
cmp "$out/p1/libzicomm.so" "$out/p2/libzicomm.so"
cd "$out/p1"
if ZICOMM_LIB="$PWD/missing.so" ./probe 2>err; then exit 1; fi
grep missing.so err
export ZICOMM_LIB="$PWD/libzicomm.so"
python3 - <<'PY'
import subprocess,time,statistics
def launch():
    start=time.perf_counter_ns()
    assert subprocess.check_output(["./probe"]).strip()==b"16842752"
    return (time.perf_counter_ns()-start)/1e6
launch()
a=[launch() for _ in range(11)]
print("ms",a,"median",statistics.median(a))
PY
