#!/bin/sh
set -eu
prefix=$(cd "$1" && pwd)
fixtures=$2
exports=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
case $(uname -s) in
    Linux)
        shared=libzicomm.so
        nm -g --defined-only "$prefix/lib/libzicomm.a" | awk 'NF == 3 {print $NF}' | LC_ALL=C sort >"$work/static"
        nm -D --defined-only "$prefix/lib/$shared" | awk '{print $NF}' | LC_ALL=C sort >"$work/symbols"
        ;;
    Darwin)
        shared=libzicomm.dylib
        nm -gUj "$prefix/lib/libzicomm.a" | sed -n 's/^_\([[:alnum:]_]*\)$/\1/p' | LC_ALL=C sort >"$work/static"
        # Mach-O synthesizes these two symbols as image bookkeeping.
        nm -gUj "$prefix/lib/$shared" | sed '/^___dso_handle$/d; /^__mh_dylib_header$/d; s/^_//' | LC_ALL=C sort >"$work/symbols"
        ;;
    *) exit 1 ;;
esac
diff -u "$exports" "$work/symbols"
diff -u "$exports" "$work/static"
for library in libzicomm.a "$shared"; do
    "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -I"$prefix/include" \
        "$fixtures/consumer.c" "$prefix/lib/$library" -Wl,-rpath,"$prefix/lib" -o "$work/consumer"
    "$work/consumer"
    "${CXX:-c++}" -std=c++11 -Wall -Wextra -Werror -I"$prefix/include" \
        "$fixtures/consumer.cpp" "$prefix/lib/$library" -Wl,-rpath,"$prefix/lib" -o "$work/consumer-cpp"
    "$work/consumer-cpp"
done
printf 'ABI qualified: %s exported symbols, C11 and C++11 static and shared consumers\n' "$(wc -l < "$exports")"
