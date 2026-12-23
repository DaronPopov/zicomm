import { Native } from "../index"
import assert from "node:assert/strict"
const sizes = [0, 1, 64, 256, 1024, 4096, 16384, 65536]
export function schedule(n: number, rounds = 8) {
  let seed = 12345
  const ids: number[] = []
  for (let r = 0; r < rounds; r++) {
    const a = Array.from({ length: n }, (_, i) => i + 1)
    for (let i = n - 1; i > 0; i--) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
      const j = seed % (i + 1)
      ;[a[i], a[j]] = [a[j], a[i]]
    }
    ids.push(...a)
  }
  return ids
}
export function payload(id: number, r: number, b = new Uint8Array(sizes[r % 8])) {
  for (let i = 0; i < b.length; i++) b[i] = (id * 31 + r + i) & 255
  return b
}
// One ordered transfer per socket. Receiver confirms completion with EOF.
export function transfer(server: boolean, port: number, n: number, fragment = false, rounds = 8) {
  return new Promise<{ short: number; drains: number }>((resolve, reject) => {
    const ids = schedule(n, rounds),
      host = { hostname: "127.0.0.1", port }
    let index = 0,
      pending = 0,
      short = 0,
      drains = 0,
      done = false
    const arena = new Uint8Array(server ? 0 : 262144),
      plan = new Uint32Array(48)
    let listener: { stop(): void } | undefined, sock: Bun.Socket | undefined
    const session = new Native(n)

    const timer = setTimeout(() => end(Error("timeout")), 20000)
    function end(err?: unknown) {
      if (done) return
      done = true
      clearTimeout(timer)
      listener?.stop()
      if (err) sock?.terminate()
      try {
        session.close(!!err)
      } catch (e) {
        reject(e)
        return
      }
      if (err) reject(err)
      else resolve({ short, drains })
    }
    function pump() {
      if (done || server) return
      try {
        for (let budget = 64; budget-- && index < ids.length;) {
          if (!pending) {
            let used = 0
            while (pending < 16 && index + pending < ids.length) {
              const i = index + pending,
                id = ids[i],
                r = Math.floor(i / n),
                len = sizes[r % 8]
              if (used + len + 24 * (pending + 1) > arena.length) break
              payload(id, r, arena.subarray(used, used + len))
              plan[3 * pending] = id
              plan[3 * pending + 1] = used
              plan[3 * pending + 2] = len
              used += len
              pending++
            }
            const result = session.queue(arena, plan, pending, used + 24 * pending)
            for (let j = 0; j < pending; j++) assert.equal(result[2 + 2 * j], Math.floor((index + j) / n))
          }
          const limit = fragment ? Math.min(session.queued, 997) : session.queued
          if (session.write(sock!, limit) < limit) {
            short++
            return
          }
          if (!session.queued) {
            index += pending
            pending = 0
          }
        }
        if (index < ids.length) setImmediate(pump)
      } catch (e) {
        end(e)
      }
    }
    const socket = {
      open(s: Bun.Socket) {
        if (done || sock) {
          s.terminate()
          return
        }
        sock = s
        listener?.stop()
        pump()
      },
      drain() {
        if (index < ids.length) {
          drains++
          pump()
        }
      },
      data(source: Bun.Socket, b: Buffer) {
        if (done || source !== sock) return
        try {
          assert(server)
          while (b.length) {
            const used = session.feed(b.subarray(0, fragment ? 113 : 65560))
            assert(used > 0)
            b = b.subarray(used)
            if (session.active) {
              const got = new Uint8Array(session.length),
                r = Math.floor(index / n)
              assert.equal(session.id, ids[index++])
              assert.equal(session.kind, 2)
              assert.equal(session.seq, BigInt(r))
              session.read(got)
              assert.deepEqual(got, payload(session.id, r))
              session.settle()
              if (index === ids.length) {
                assert(!b.length)
                session.finish()
                end()
                sock!.end()
                return
              }
            }
          }
        } catch (e) {
          end(e)
        }
      },
      end(s: Bun.Socket) {
        if (done) return
        try {
          session.finish()
          assert.equal(index, ids.length)
          end()
          s.end()
        } catch (e) {
          end(e)
        }
      },
      close(source: Bun.Socket) {
        if (source === sock) end(Error("premature close"))
      },
      error(_: Bun.Socket, e: Error) {
        end(e)
      },
    }
    try {
      if (server) {
        listener = Bun.listen({ ...host, socket })
        if (import.meta.main) console.log("ready")
      } else Bun.connect({ ...host, socket }).catch(end)
    } catch (e) {
      end(e)
    }
  })
}
if (import.meta.main) {
  const [mode, port, n, frag, rounds] = Bun.argv.slice(2)
  const result = transfer(mode === "server", +port, +n, frag === "frag", Number(rounds || 8))
  console.log(await result)
}
