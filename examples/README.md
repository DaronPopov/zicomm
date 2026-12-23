# Native consumers

## Zig 0.16

Unpack the supplied Zig source archive as a directory named `zicomm` inside a new project. Run `zig init -m` there and add `.dependencies = .{ .zicomm = .{ .path = "zicomm" } },` to the top-level object in `build.zig.zon`. Keep the generated fingerprint. Replace `build.zig` with the following.

```zig
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zicomm", .{ .target = target, .optimize = optimize });
    const app = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
    });
    app.addImport("zicomm", dep.module("zicomm"));
    b.installArtifact(b.addExecutable(.{ .name = "example", .root_module = app }));
}
```

Save as `main.zig` and run `zig build && ./zig-out/bin/example`.

```zig
const z = @import("zicomm");
pub fn main() !void {
    var storage: [26]u8 = undefined;
    const wire = try z.codec.encode(&storage, .{
        .header = .{ .version = z.protocol.v1, .kind = .data, .flags = 0,
            .stream_id = 1, .sequence = 0, .len = 2 },
        .payload = "hi",
    });
    const frame = try z.codec.decode(wire);
    if (!@import("std").mem.eql(u8, frame.payload, "hi")) return error.BadPayload;
}
```

The frame borrows storage. See [native transports](../docs/native-transports.md) for optional modules and [the socket fixture](../tests/native/native_bench.zig) for descriptor adoption and disposal.

## C11 and C++11

Save as `app.c` and follow the [build and link commands](../docs/abi.md#installation-and-linking). The same source compiles as C++11. For session management see the [C](../tests/abi/consumer.c) and [C++](../tests/abi/consumer.cpp) consumers.

```c
#include <zicomm/zicomm.h>
#include <string.h>
int main(void) {
    const uint8_t data[] = {'h', 'i'};
    const zicomm_header header = {0, 1, 2, 1, 2, 0, 0};
    uint8_t wire[26];
    size_t used;
    zicomm_frame frame;
    if (zicomm_frame_encode(&header, data, 2, wire, sizeof wire, &used)) return 1;
    if (zicomm_frame_decode(wire, used, &frame)) return 1;
    return frame.payload.len != 2 || memcmp(frame.payload.data, data, 2);
}
```
