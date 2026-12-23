import path from "../../zig-out/lib/libzicomm.so" with { type: "file" }
process.env.ZICOMM_LIB = path
const { Session, version } = await import("../index")
using s = new Session(1)
s.open(1)
const { wire } = s.commit(1, new Uint8Array([42]))
s.sent()
s.feed(wire)
if (s.accept().payload[0] !== 42) throw Error("payload")
s.settle()
console.log(version(), path)
