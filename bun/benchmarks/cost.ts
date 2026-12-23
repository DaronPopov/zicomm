import { dlopen, ptr } from "bun:ffi"
import { encode, decode } from "../index"
const z = dlopen(import.meta.dir + "/../../zig-out/bun-cost.so", {
  noop: { args: [], returns: "void" },
  scalar: { args: ["u32"], returns: "u32" },
  byte: { args: ["ptr"], returns: "u8" },
  pair: { args: ["ptr", "u32"], returns: "u32" },
  inspect: { args: ["ptr"], returns: "u32" },
  allocate: { args: ["u32"], returns: "ptr" },
  discard: { args: ["ptr"], returns: "void" },
}).symbols
let sink: any
const now = Bun.nanoseconds
console.log("case,bytes,trial,ns_op")
for (const n of [64, 65536]) {
  const b = new Uint8Array(n),
    a = ptr(b),
    d = new Uint8Array(n)
  const empty = () => {}
  const cases = {
    empty: () => empty(),
    noop: () => z.noop(),
    scalar: () => z.scalar(n),
    pointer: () => z.byte(a),
    typed: () => z.byte(b),
    conversion: () => ptr(b),
    pair: () => z.pair(b, n),
    struct: () => z.inspect(b),
    status: () => {
      const r = z.scalar(0)
      if (r) throw Error(String(r))
      return r
    },
    object: () => ({ id: 1, seq: 0n, payload: b }),
    zero: () => new Uint8Array(n),
    touch: () => new Uint8Array(n).fill(7),
    native: () => z.discard(z.allocate(n)),
    copy: () => d.set(b),
    codec: () => decode(encode(1, 0n, b)),
  }
  for (const [name, f] of Object.entries(cases)) {
    for (let r = -1; r <= 5; r++) {
      const count = r < 0 ? 1 : n === 64 ? 50000 : 3000,
        t = now()
      for (let i = 0; i < count; i++) sink = f()
      if (r !== 0) console.log([name, n, r, (now() - t) / count].join(","))
    }
  }
}
if (!sink) throw Error()
