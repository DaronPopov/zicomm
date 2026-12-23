#!/bin/sh
set -eu
cd "$(dirname "$0")"
out=../zig-out/b01
mkdir -p "$out"
for id in a b; do
    sh build.sh --cache-dir "zig-out/b01/cache-$id" --prefix "zig-out/b01/$id"
    strip -o "$out/libzicomm.so" "$out/$id/lib/libzicomm.so"
    sha256sum "$out/$id/lib/libzicomm.so" "$out/libzicomm.so"
    bun build --compile embedded.ts --outfile "$out/probe"
    sha256sum "$out/probe"
    cp "$out/probe" "$out/$id/probe"
done
cd "$out"
cmp a/probe b/probe || echo 'executable differs'
stat -c '%s %n' probe libzicomm.so
work=$(mktemp -d)
trap 'rm -f "$work/probe"; rmdir "$work"' EXIT
cp probe "$work/"
cd "$work"
strace -f -e trace=openat,memfd_create ./probe 2>&1 | grep -E 'zicomm|memfd|.bun-'
python3 - <<'PY'
import statistics, subprocess, time
samples=[]
for i in range(11):
    t=time.perf_counter_ns()
    assert subprocess.check_output(['./probe']).startswith(b'16842752 ')
    if i: samples.append((time.perf_counter_ns()-t)/1e6)
print('launch through exit ms',samples,'median',statistics.median(samples))
PY
