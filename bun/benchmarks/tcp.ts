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
  const a=new Float64Array(16),lastWrite=[0,0]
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
          let t=now();const id = (sent % m) + 1,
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
            a[0]+=now()-t;t=now()
            native!.prepare(id,p);a[1]+=now()-t;t=now()
            const assigned=native!.commit();a[2]+=now()-t;t=now()
            if (assigned !== seq) throw Error("send order")
            s.wire(tx);a[3]+=now()-t
            wire = tx
          } else wire = mode === "lite" ? tsEncode(id, seq, p) : tx
        }
        let t=now()
        const suffix=offset?wire.subarray(offset):wire
        if(offset)a[5]+=now()-t
        t=now();const k=sock.write(suffix)
        const end=now();lastWrite[+client]=end;a[4]+=end-t;a[12]++
        if (k < 0) throw Error("write")
        offset += k
        if (offset < stride) {
          a[13]++;held = true
          return
        }
        owned?.sent()
        t=now();s?.sent();a[11]+=now()-t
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
        if(lastWrite[+!client]){a[6]+=now()-lastWrite[+!client];lastWrite[+!client]=0}
        a[14]++
        while (b.length) {
          const id = (received % m) + 1,
            seq = BigInt(Math.floor(received / m))
          const k = Math.min(stride - used, b.length)
          const part = k === b.length ? b : b.subarray(0, k)
          if (s) {
            const t=now(),used=s.feed(part,false);a[7]+=now()-t;a[15]++;if (used !== k) throw Error("cursor")
          } else if (owned) {
            if (owned.feed(part).used !== k) throw Error("cursor")
          } else if (mode === "lite") rx.set(part, used)
          used += k
          b = b.subarray(k)
          if (used < stride) continue
          used = 0
          if (s) {
            let t=now();native!.accept();a[8]+=now()-t;t=now()
            const item={id:s.id,seq:s.seq,length:s.length,kind:s.kind};a[9]+=now()-t;t=now()
            if (item.id !== id || item.seq !== seq || item.length !== n || item.kind !== 2) throw Error("metadata")
            a[10]+=now()-t;t=now();s.settle();a[11]+=now()-t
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
            if(trial>=0)console.log([n,window,trial,N,dt,...a].join(","));a.fill(0)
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
console.log("n,window,trial,N,ns,submission,prepare,commit,wire,write,shortSuffix,dispatch,feed,admit,result,consumer,settle,writes,short,callbacks,feeds")
for(const n of [64,65536]) for(const w of [1,128]) await test("native",n,8,w)
