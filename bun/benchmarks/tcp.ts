import { Native, Session } from "../index"
import { Reference } from "./reference"
import { tsEncode, tsDecode } from "./framing"
import { now, emit, sizes, streams, header } from "./measure"

async function test(mode: string, n: number, m: number, window: number) {
  const N = n >= 16384 ? 256 : 768
  const p = new Uint8Array(n),
    stride = n + 24,
    times = new Float64Array(N)
  const starts = new Float64Array(window)
  let start = 0,
    cpu = process.cpuUsage(),
    last = now(),
    lag = 0,
    trial = -1,
    finished = false
  const tick = setInterval(() => {
    const t = now()
    lag = Math.max(lag, t - last - 1e6)
    last = t
  }, 1)
  const { promise, resolve, reject } = Promise.withResolvers<void>()
  const timer = setTimeout(() => reject(Error("timeout")), 20000)
  let closed = 0
  function endpoint(client: boolean) {
    const owned = mode === "owned" ? new Session(m) : null
    const ref = mode === "reference" ? new Reference(m) : null
    const native = mode === "native" ? new Native(m) : null
    const s = native ?? ref
    const keys = Array.from({ length: m }, (_, i) => {
      owned?.open(i + 1)
      return ref?.open(i + 1)
    })
    const tx = new Uint8Array(stride),
      rx = new Uint8Array(stride)
    let sent = 0,
      received = 0,
      offset = 0,
      used = 0,
      wire: Uint8Array | null = null
    let held = false
    function pump(sock: Bun.Socket) {
      if (held || finished) return
      while (sent < (client ? Math.min(received + window, (trial + 2) * N) : received)) {
        if (!wire) {
          const id = (sent % m) + 1,
            seq = BigInt(Math.floor(sent / m))
          if (client) {
            if (sent % N === 0) {
              cpu = process.cpuUsage()
              start = last = now()
              lag = 0
            }
            starts[sent % window] = now()
          }
          if (owned) wire = owned.commit(id, p).wire
          else if (s) {
            const assigned = native ? native.send(id, p) : ref!.send(keys[id - 1]!, p)
            if (assigned !== seq) throw Error("send order")
            s.wire(tx)
            wire = tx
          } else wire = mode === "lite" ? tsEncode(id, seq, p) : tx
        }
        const k = sock.write(offset ? wire.subarray(offset) : wire)
        if (k < 0) throw Error("write")
        offset += k
        if (offset < stride) {
          held = true
          return
        }
        owned?.sent()
        s?.sent()
        sent++
        wire = null
        offset = 0
      }
    }
    return {
      open(sock: Bun.Socket) {
        if (client) pump(sock)
      },
      drain(sock: Bun.Socket) {
        held = false
        pump(sock)
      },
      error(_: Bun.Socket, e: Error) {
        reject(e)
      },
      close() {
        s?.close()
        owned?.close()
        if (!finished) reject(Error("early close"))
        if (++closed === 2) resolve()
      },
      data(sock: Bun.Socket, b: Buffer) {
        while (b.length) {
          const id = (received % m) + 1,
            seq = BigInt(Math.floor(received / m))
          const k = Math.min(stride - used, b.length)
          const part = k === b.length ? b : b.subarray(0, k)
          if (s) {
            if (s.feed(part) !== k) throw Error("cursor")
          } else if (owned) {
            if (owned.feed(part).used !== k) throw Error("cursor")
          } else if (mode === "lite") rx.set(part, used)
          used += k
          b = b.subarray(k)
          if (used < stride) continue
          used = 0
          if (s) {
            if (s.id !== id || s.seq !== seq || s.length !== n || s.kind !== 2) throw Error("metadata")
            s.settle()
          } else if (owned || mode === "lite") {
            const f = owned ? owned.accept() : tsDecode(rx)
            if (f.id !== id || f.seq !== seq || f.payload.length !== n || f.kind !== 2)
              throw Error("metadata")
            owned?.settle()
          }
          if (client) times[received % N] = now() - starts[received % window]
          received++
          if (client && received % N === 0) {
            const dt = now() - start,
              u = process.cpuUsage(cpu)
            if (trial >= 0) emit("tcp-" + mode, n, m, window, trial, N, dt, times, u, lag)
            if (++trial === 5) {
              finished = true
              sock.end()
              return
            }
          }
        }
        pump(sock)
      },
    }
  }
  const hostname = "127.0.0.1"
  const server = Bun.listen({ hostname, port: 0, socket: endpoint(false) })
  try {
    await Bun.connect({ hostname, port: server.port, socket: endpoint(true) })
    await promise
  } finally {
    server.stop(true)
    clearTimeout(timer)
    clearInterval(tick)
  }
}
console.log(header)
for (const n of sizes)
  for (const m of streams)
    for (const w of [1, 16])
      for (const mode of ["raw", "lite", "owned", "reference", "native"]) await test(mode, n, m, w)
