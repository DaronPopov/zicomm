set -eu
cc -O3 -Wall -Wextra -std=c11 -I../include native.c -L../zig-out/lib -lzicomm -Wl,-rpath,"$PWD/../zig-out/lib" -o ../zig-out/native
