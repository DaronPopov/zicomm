import { Native } from "../index"
import { check } from "../abi"
import { now } from "./measure"
import assert from "node:assert/strict"
console.log("bytes,batch,trial,oldest_wait_ns,fill_ns,process_ns,heartbeat_ns")
for (const n of [64, 65536])
  for (const b of [1, 2, 4, 8, 16, 32, 64, 128]) {
    using s = new Native(8)
    const data = new Uint8Array(n * b),
      w = new Uint8Array(0)
    const rows = new BigUint64Array(b * 4),
      progress = new Uint32Array(4)
    for (let r = -1; r < 20; r++) {
      let fill = 0,
        oldest = 0
      const tick = Bun.sleep(1).then(now)
      const start = now()
      for (let i = 0; i < b; i++) {
        if (i) await new Promise<void>((done) => setImmediate(done))
        const t = now()
        if (!i) oldest = t
        rows[4 * i] = BigInt(1 + (i % 8))
        fill += now() - t
      }
      const t = now()
      check(Native.run(s, 3, b, n, data, w, rows, progress))
      const dt = now() - t
      assert.equal(progress[0], b)
      const lag = Math.max(0, (await tick) - start - 1e6)
      if (r >= 0) console.log([n, b, r, t - oldest, fill, dt, lag].join(","))
    }
  }
