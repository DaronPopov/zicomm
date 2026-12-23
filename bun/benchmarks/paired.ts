// Matched metadata consumers, identical pre-filled input slabs and result rows.
import { Native } from "../index"
import { check } from "../abi"
import { Reference } from "./reference"
import { now, emit, sizes, streams, header } from "./measure"
function pair(n: number, m: number, b: number) {
  const s = new Native(m),
    ref = new Reference(m)
  const keys = Array.from({ length: m }, (_, i) => ref.open(i + 1))
  const rows = new BigUint64Array(4 * b),
    status = new Uint32Array(4)
  const input = new Uint8Array(n * b),
    empty = new Uint8Array(0)
  const frames = Array.from({ length: b }, (_, i) => input.subarray(i * n, (i + 1) * n))
  function run(native: boolean) {
    if (native) check(Native.run(s, 3, b, n, input, empty, rows, status))
    else
      for (let i = 0; i < b; i++) {
        const id = Number(rows[4 * i])
        const seq = ref.send(keys[id - 1], frames[i])
        ref.local()
        ref.sent()
        if (ref.id !== id || ref.seq !== seq || ref.length !== n || ref.kind !== 2) throw Error("metadata")
        rows[4 * i + 1] = seq
        rows[4 * i + 2] = BigInt(ref.length)
        rows[4 * i + 3] = BigInt(ref.kind)
        ref.settle()
      }
  }
  return async () => {
    const K = Math.max(32, Math.ceil(Math.min(16000, 32000000 / (n + 1)) / b)),
      times = new Float64Array(K)
    for (let r = -2; r < 5; r++) {
      const seq0 = new BigUint64Array(2)
      for (const native of [!!(r & 1), !(r & 1)]) {
        const tick = Bun.sleep(1).then(now),
          cpu = process.cpuUsage(),
          start = now()
        let form = 0
        for (let j = 0; j < K; j++) {
          const a = now()
          for (let i = 0; i < b; i++) rows[4 * i] = BigInt(1 + ((j * b + i) % m))
          const t = now()
          form += t - a
          run(native)
          times[j] = now() - t
        }
        const dt = now() - start,
          u = process.cpuUsage(cpu)
        seq0[+native] = rows[1]
        const lag = Math.max(0, (await tick) - start - 1e6)
        if (r >= 0)
          emit(native ? "paired-native" : "paired-ts", n, m, b, r, K * b, dt, times, u, lag, form / K)
      }
      if (seq0[0] !== seq0[1]) throw Error("different sequence")
    }
    s.close()
    ref.close()
  }
}
console.log(header)
for (const n of sizes)
  for (const m of streams) for (const b of [1, 2, 4, 8, 16, 32, 64, 128]) await pair(n, m, b)()
