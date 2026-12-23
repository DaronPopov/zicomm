import { Native } from "../index"
import { check } from "../abi"
import { now } from "./measure"
import assert from "node:assert/strict"
console.log("bytes,batch,frames,rss_B,elapsed_ns,lag_p50_ns,lag_p95_ns,lag_p99_ns,lag_max_ns")
for (const [n, b] of [
  [64, 16],
  [65536, 128],
]) {
  using s = new Native(128)
  const data = new Uint8Array(n * b),
    w = new Uint8Array(),
    rows = new BigUint64Array(b * 4),
    status = new Uint32Array(4)
  for (let i = 0; i < b; i++) rows[4 * i] = BigInt(i + 1)
  const run = () => check(Native.run(s, 3, b, n, data, w, rows, status))
  for (let i = 0; i < 100; i++) run()
  Bun.gc(true)
  const start = now()
  let done = 0
  for (let phase = 0; phase < 5; phase++) {
    const lag: number[] = []
    let last = now()
    const timer = setInterval(() => {
      const t = now()
      lag.push(Math.max(0, t - last - 1e6))
      last = t
    }, 1)
    const end = last + 300e6
    do {
      run()
      done += b
      await new Promise<void>((resolve) => setImmediate(resolve))
    } while (now() < end)
    clearInterval(timer)
    lag.sort((a, b) => a - b)
    assert(lag.length > 30)
    const q = (x: number) => lag[Math.floor(x * lag.length)]
    assert.equal(rows[1], BigInt(done / b + 99))
    console.log(
      [n, b, done, process.memoryUsage().rss, now() - start, q(0.5), q(0.95), q(0.99), lag.at(-1)].join(","),
    )
  }
}
