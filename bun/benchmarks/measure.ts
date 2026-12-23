import { Session, encode, decode, Native, Pool, Slot } from "../index"
import { tsEncode, tsDecode } from "./framing"
import { check } from "../abi"
import { Reference } from "./reference"
export const sizes = [0, 1, 64, 256, 1024, 4096, 16384, 65536]
export const streams = [1, 8, 32, 128]
export const header =
  "mode,bytes,streams,batch,trial,N,elapsed_ns,p50_ns,p95_ns,p99_ns,cpu_pct,rss_KiB,lag_ns,form_ns"
export const now = Bun.nanoseconds
export function workload(mode: string, n: number, m: number, b: number) {
  const p = new Uint8Array(n),
    wire = new Uint8Array(n + 24),
    out = new Uint8Array(n)
  const slot = new Slot(n)
  const pool = new Pool(n, 4)
  const ref = new Reference(m),
    keys = Array.from({ length: m }, (_, j) => ref.open(j + 1))
  const owned = new Session(m)
  for (let i = 1; i <= m; i++) owned.open(i)
  const s = new Native(m)
  const rows = new BigUint64Array(4 * b),
    progress = new Uint32Array(4)
  const data = new Uint8Array(n * b),
    wires = new Uint8Array((n + 24) * b)
  const fused = mode === "fused" || mode === "both"
  const reduced = mode === "borrow" || mode === "both"
  function form(j: number) {
    for (let k = 0; k < b; k++) {
      rows[k * 4] = BigInt(((j + k) % m) + 1)
      rows[k * 4 + 1] = BigInt(Math.floor((j + k) / m))
    }
  }
  function batch(op: number) {
    check(Native.run(op === 3 ? s : null, op, b, n, data, wires, rows, progress))
  }
  form(0)
  batch(0)
  function run(j: number) {
    const id = (j % m) + 1
    if (mode.startsWith("batch")) {
      if (mode === "batch-pair") {
        batch(0)
        batch(1)
      } else batch(mode === "batch-encode" ? 0 : mode === "batch-decode" ? 1 : mode === "batch-codec" ? 2 : 3)
      if (progress[0] !== b || (mode !== "batch-encode" && rows[2] !== BigInt(n))) throw Error()
      return
    }
    if (mode.startsWith("codec")) {
      const seq = BigInt(Math.floor(j / m))
      if (mode === "codec-owned" || mode === "codec-ts") {
        const f = mode === "codec-owned" ? decode(encode(id, seq, p)) : tsDecode(tsEncode(id, seq, p))
        if (f.seq !== seq || f.payload.length !== n) throw Error()
      } else {
        const lease = mode === "codec-pool" ? pool.acquire() : null
        const { codec, wire } = lease?.slot ?? slot
        codec.encode(id, seq, p, wire)
        if (codec.decode(wire) !== seq || codec.length !== n) throw Error()
        lease?.release()
      }
      return
    }
    if (mode === "owned") {
      const frame = owned.commit(id, p)
      owned.feed(frame.wire)
      owned.sent()
      const f = owned.accept()
      owned.settle()
      if (f.seq !== frame.seq || f.payload.length !== n) throw Error()
      return
    }
    if (mode === "reference") {
      const seq = ref.send(keys[id - 1], p)
      ref.local()
      ref.sent()
      if (ref.seq !== seq || ref.length !== n) throw Error()
      ref.settle()
      return
    }
    if (!fused) s.prepare(id, p)
    const seq = fused ? s.send(id, p) : s.commit()
    if (reduced) s.local(fused)
    else {
      s.wire(wire)
      s.feed(wire, fused)
    }
    s.sent()
    if (!fused) s.accept()
    if (!reduced) s.read(out)
    if (s.seq !== seq || s.length !== n) throw Error()
    s.settle()
  }
  return {
    run,
    form,
    close() {
      s.close()
      ref.close()
      owned.close()
    },
  }
}
export function emit(
  mode: string,
  n: number,
  m: number,
  b: number,
  r: number,
  N: number,
  dt: number,
  times: Float64Array,
  cpu: NodeJS.CpuUsage,
  lag: number,
  form = 0,
  extra: number[] = [],
) {
  times.sort()
  const q = (x: number) => times[Math.floor(x * times.length)]
  console.log(
    [
      mode,
      n,
      m,
      b,
      r,
      N,
      dt,
      q(0.5),
      q(0.95),
      q(0.99),
      (100000 * (cpu.user + cpu.system)) / dt,
      process.resourceUsage().maxRSS,
      lag,
      form,
      ...extra,
    ].join(","),
  )
}
async function measure(mode: string, n: number, m: number, b: number) {
  const w = workload(mode, n, m, b),
    batch = mode.startsWith("batch")
  const K = Math.max(16, Math.ceil(Math.min(5000, 16000000 / (n + 1)) / b))
  const times = new Float64Array(K)
  for (let r = -1; r < 5; r++) {
    const tick = Bun.sleep(1).then(now)
    const cpu = process.cpuUsage(),
      start = now()
    let form = 0
    for (let i = 0; i < K; i++) {
      if (batch) {
        const t = now()
        w.form(i * b)
        form += now() - t
      }
      const t = now()
      w.run(i * b)
      times[i] = now() - t
    }
    const dt = now() - start,
      u = process.cpuUsage(cpu),
      lag = Math.max(0, (await tick) - start - 1e6)
    if (r >= 0) emit(mode, n, m, b, r, K * b, dt, times, u, lag, form / K)
  }
  w.close()
}
if (import.meta.main) {
  console.log(header)
  for (const n of sizes)
    for (const m of streams) {
      for (const mode of [
        "codec-owned",
        "codec-ts",
        "codec-reuse",
        "codec-pool",
        "owned",
        "persistent",
        "borrow",
        "fused",
        "both",
        "reference",
      ])
        await measure(mode, n, m, 1)
      for (const b of [1, 2, 4, 8, 16, 32, 64, 128])
        for (const mode of ["batch-encode", "batch-decode", "batch-pair", "batch-codec", "batch-session"])
          await measure(mode, n, m, b)
    }
}
