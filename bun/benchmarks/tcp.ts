import { Native, Session } from "../index"
import { Reference } from "./reference"
import { tsEncode, tsDecode } from "./framing"
import { now, emit, sizes, streams, header } from "./measure"

const opts = process.env
const trials = Number(opts.TRIALS || 5)
const modes = ["raw", "lite", "owned", "reference", "refpack", "refdirect", "native", "pack"]
const extra =
  "depth,budget,session,nodelay,writes,write_bytes,short,callbacks,max_frames,max_bytes,peak_queue,calls,rx_calls,deferrals,end_ns"
async function test(
  mode: string,
  n: number,
  m: number,
  window: number,
  depth = window,
  budget = 262144,
  session = 0,
  nd = true,
) {
  const N = Number(opts.COUNT || (n >= 16384 || n < 0 ? 384 : 1536))
  if (![...modes, "tx", "rx"].includes(mode) || ![N, trials].every((k) => Number.isSafeInteger(k) && k > 0))
    throw RangeError("workload")
  const slow = Number(opts.SLOW || 0)
  const cap = Number(opts.RX || 128)
  if (
    ![cap, window, depth, m].every((k) => Number.isInteger(k) && k >= 1 && k <= 128) ||
    !Number.isInteger(budget) ||
    budget > 1048576 ||
    budget < 24 + (n < 0 ? 65536 : n) ||
    !Number.isInteger(n) ||
    n < -1 ||
    n > 65536
  )
    throw RangeError("invalid transport bounds")
  const max = n < 0 ? 65536 : n,
    arena = new Uint8Array(max)
  const payloads = n < 0 ? sizes.map((len) => arena.subarray(0, len)) : [arena]
  const payload = (i: number) => payloads[i % payloads.length]
  const times = new Float64Array(N),
    starts = new Float64Array(window)
  let start = 0,
    cpu = process.cpuUsage(),
    last = now(),
    lag = 0,
    trial = -1,
    finished = false,
    closed = 0
  let writes = 0,
    bytes = 0,
    short = 0,
    callbacks = 0,
    maxFrames = 0,
    maxBytes = 0,
    peak = 0,
    calls = 0,
    rxCalls = 0,
    formation = 0,
    defers = 0
  const tick = setInterval(() => {
    const t = now()
    lag = Math.max(lag, t - last - 1e6)
    last = t
  }, 1)
  const { promise, resolve, reject } = Promise.withResolvers<void>()
  const timer = setTimeout(() => reject(Error("timeout")), 30000)
  function endpoint(client: boolean) {
    const packed = ["pack", "tx"].includes(mode),
      batched = ["pack", "rx"].includes(mode)
    const grouped = mode === "refpack" || mode === "refdirect"
    const tx = new Uint8Array(grouped ? budget : max + 24)
    const ref =
      mode === "reference" || grouped ? new Reference(m, mode === "refdirect" ? tx : undefined) : null
    const owned = mode === "owned" ? new Session(m) : null
    const native = packed || batched || mode === "native" ? new Native(m) : null
    const keys = Array.from({ length: m }, (_, i) => {
      owned?.open(i + 1)
      return ref?.open(i + 1)
    })
    const plan = new Uint32Array(384)
    const rx = new Uint8Array(max + 24)
    let sent = 0,
      received = 0,
      used = 0,
      offset = 0,
      pending = 0,
      total = 0,
      wire = tx,
      held = false
    function pump(sock: Bun.Socket) {
      if (held || finished) return
      const end = client ? Math.min(received + window, (trial + 2) * N) : received
      while (sent < end) {
        if (!pending) {
          const t = now()
          if (client && sent % N === 0) {
            start = last = t
            lag = 0
            cpu = process.cpuUsage()
          }
          const limit = packed || grouped ? depth : 1
          total = 0
          while (pending < limit && sent + pending < end) {
            const i = sent + pending,
              len = payload(i).length
            if (total + len + 24 > budget) break
            if (client) starts[i % window] = t
            plan[3 * pending] = (i % m) + 1
            plan[3 * pending + 2] = len
            total += len + 24
            pending++
          }
          if (!pending) throw Error("budget smaller than frame")
          if (packed) {
            const result = native!.queue(arena, plan, pending, total)
            calls++
            if (result[1] !== pending || result[0] !== total) throw Error("progress")
            for (let i = 0; i < pending; i++)
              if (result[2 + i * 2] !== Math.floor((sent + i) / m) || result[3 + i * 2])
                throw Error("send order")
          } else {
            let at = 0
            for (let j = 0; j < pending; j++) {
              const i = sent + j,
                id = (i % m) + 1,
                p = payload(i),
                seq = BigInt(Math.floor(i / m))
              if (owned) {
                const frame = owned.commit(id, p)
                if (frame.seq !== seq) throw Error("commit")
                wire = frame.wire
                calls += 3
              } else if (native) {
                if (native.send(id, p) !== seq) throw Error("send")
                native.wire(tx)
                calls += 2
              } else if (ref) {
                if (ref.send(keys[id - 1]!, p, mode === "refdirect" ? at : 0) !== seq) throw Error("send")
                if (mode !== "refdirect") ref.wire(tx.subarray(at, at + p.length + 24))
                if (grouped) ref.sent()
              } else if (mode === "lite") wire = tsEncode(id, seq, p)
              at += p.length + 24
            }
          }
          peak = Math.max(peak, total)
          formation += now() - t
        }
        const k = packed
          ? native!.write(sock)
          : sock.write(offset || total !== wire.length ? wire.subarray(offset, total) : wire)
        if (k < 0) throw Error("write")
        writes++
        bytes += k
        offset += k
        if (offset < total) {
          short++
          held = true
          return
        }
        if (!packed) {
          if (owned || native) {
            ;(owned ?? native)!.sent()
            calls++
          }
          if (mode === "reference") ref!.sent()
        }
        sent += pending
        pending = offset = 0
      }
    }
    function complete() {
      if (client) {
        times[received % N] = now() - starts[received % window]
        starts[received % window] = 0
      }
      received++
    }
    function processData(sock: Bun.Socket, b: Uint8Array, paused = false) {
      if (finished) return
      const before = received
      let pos = 0
      while (pos < b.length && received - before < cap && pos < 1048576) {
        if (batched) {
          const r = native!.consume(b.subarray(pos, Math.min(b.length, 1048576)), cap - (received - before))
          calls++
          rxCalls++
          if (!r[0]) throw Error("no progress")
          pos += r[0]
          for (let j = 0; j < r[1]; j++) {
            const i = 2 + 5 * j
            if (
              r[i] !== (received % m) + 1 ||
              r[i + 1] !== Math.floor(received / m) ||
              r[i + 2] ||
              r[i + 3] !== payload(received).length ||
              r[i + 4] !== 2
            )
              throw Error("correlation")
            complete()
          }
        } else {
          const stride = payload(received).length + 24
          const k = Math.min(stride - used, b.length - pos, 1048576 - pos)
          const part = !pos && k === b.length ? b : b.subarray(pos, pos + k)
          const s = native ?? ref
          if (s) {
            if (s.feed(part) !== k) throw Error("cursor")
            if (native) {
              calls++
              rxCalls++
            }
          } else if (owned) {
            if (owned.feed(part).used !== k) throw Error("cursor")
            calls++
            rxCalls++
          } else if (mode === "lite") rx.set(part, used)
          pos += k
          used += k
          if (used < stride) continue
          used = 0
          if (mode !== "raw") {
            const f = s ?? (owned ? owned.accept() : tsDecode(rx.subarray(0, stride)))
            if (
              f.id !== (received % m) + 1 ||
              f.seq !== BigInt(Math.floor(received / m)) ||
              f.kind !== 2 ||
              ("length" in f ? f.length : f.payload.length) !== stride - 24
            )
              throw Error("correlation")
            s?.settle()
            owned?.settle()
            if (native) calls++
            if (owned) calls += stride === 24 ? 2 : 3
          }
          complete()
        }
      }
      maxFrames = Math.max(maxFrames, received - before)
      maxBytes = Math.max(maxBytes, pos)
      if (client && received % N === 0 && received > before) {
        const end = now(),
          dt = end - start,
          u = process.cpuUsage(cpu)
        if (trial >= 0)
          emit("tcp-" + mode, n, m, window, trial, N, dt, times, u, lag, formation / (2 * N), [
            depth,
            budget,
            session,
            +nd,
            writes,
            bytes,
            short,
            callbacks,
            maxFrames,
            maxBytes,
            peak,
            calls,
            rxCalls,
            defers,
            end,
          ])
        writes =
          bytes =
          short =
          callbacks =
          maxFrames =
          maxBytes =
          peak =
          calls =
          rxCalls =
          formation =
          defers =
            0
        if (++trial === trials) {
          finished = true
          sock.end()
          return
        }
      }
      pump(sock)
      if (pos < b.length) {
        defers++
        if (!paused) sock.pause()
        const rest = paused ? b.subarray(pos) : Uint8Array.from(b.subarray(pos))
        setImmediate(() => processData(sock, rest, true))
      } else if (paused && !finished) sock.resume()
    }
    return {
      open(sock: Bun.Socket) {
        sock.setNoDelay(nd)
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
        native?.close(!finished)
        owned?.close(!finished)
        ref?.close()
        if (!finished) reject(Error("early close"))
        if (++closed === 2) resolve()
      },
      data(sock: Bun.Socket, b: Buffer) {
        callbacks++
        if (!client && slow) {
          sock.pause()
          const retained = Uint8Array.from(b)
          setTimeout(() => processData(sock, retained, true), slow)
        } else processData(sock, b)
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
const sessions = Number(opts.SESSIONS || 1)
if (!Number.isInteger(sessions) || sessions < 1 || sessions > 128) throw RangeError("sessions")
console.log(header + "," + extra)
const list = (k: string, fallback: number[]) => opts[k]?.split(",").map(Number) ?? fallback
for (const n of list("BYTES", sizes))
  for (const m of list("STREAMS", streams))
    for (const w of list("WINDOW", [1, 16]))
      for (const d of list("DEPTH", [Math.min(w, 128)]))
        for (const budget of list("BUDGET", [262144]))
          for (const mode of opts.MODES?.split(",") ?? modes)
            await Promise.all(
              Array.from({ length: sessions }, (_, i) =>
                test(mode, n, m, w, d, budget, i, opts.NODELAY !== "0"),
              ),
            )
