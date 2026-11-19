const zicomm = @import("zicomm");

test "all top-level modules are importable" {
    _ = zicomm.abi;
    _ = zicomm.protocol;
    _ = zicomm.codec;
    _ = zicomm.frame;
    _ = zicomm.session;
    _ = zicomm.security;
    _ = zicomm.stream;
    _ = zicomm.transport;
}
