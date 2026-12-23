import { dlopen, type Pointer } from "bun:ffi"
import { abi, check, idOK, size, valid } from "./abi"
export { Native } from "./native"
export const version = abi.zicomm_abi_version

// The convenience functions and reusable DATA codec share the wire implementation.
function writeFrame(
  header: BigUint64Array,
  fields: DataView,
  written: BigUint64Array,
  id: number,
  seq: bigint,
  p: Uint8Array,
  out: Uint8Array,
  kind: number,
  limit: number,
) {
  idOK(id)
  valid(typeof seq === "bigint" && seq >= 0n && seq <= 0xffffffffffffffffn)
  const n = size(p),
    cap = size(out, limit)
  header[0] = seq
  fields.setUint32(8, id, true)
  fields.setUint32(12, n, true)
  fields.setUint16(16, 1, true)
  fields.setUint8(18, kind)
  check(abi.zicomm_frame_encode(header, n ? p : null, n, out, cap, written))
  return n + 24
}
export class Codec {
  #header = new BigUint64Array(3)
  #fields = new DataView(this.#header.buffer)
  #written = new BigUint64Array(1)
  #result = new BigUint64Array(5)
  #r = new DataView(this.#result.buffer)
  encode(id: number, seq: bigint, p: Uint8Array, out: Uint8Array) {
    return writeFrame(this.#header, this.#fields, this.#written, id, seq, p, out, 2, 65560)
  }
  decode(w: Uint8Array) {
    check(abi.zicomm_frame_decode(w, size(w, 65560), this.#result))
    this.#result[3] = 0n
    return this.#result[0]
  }
  get id() {
    return this.#r.getUint32(8, true)
  }
  get kind() {
    return this.#r.getUint8(18)
  }
  get length() {
    return this.#r.getUint32(12, true)
  }
}

const frames = new Codec()
export function encode(
  id: number,
  seq: bigint,
  p: Uint8Array,
  out = new Uint8Array(24 + p.length),
  kind = 2,
) {
  valid(kind === 1 || kind === 2 || kind === 3)
  const header = new BigUint64Array(3)
  const n = writeFrame(
    header,
    new DataView(header.buffer),
    new BigUint64Array(1),
    id,
    seq,
    p,
    out,
    kind,
    Number.MAX_SAFE_INTEGER,
  )
  return out.subarray(0, n)
}
export function decode(w: Uint8Array) {
  const seq = frames.decode(w)
  return { id: frames.id, seq, kind: frames.kind, payload: w.subarray(24) }
}

// Fixed storage, private metadata. Caller owns each wire until reusing this slot.
export class Slot {
  readonly codec = new Codec()
  readonly wire: Uint8Array
  constructor(n: number) {
    valid(Number.isInteger(n) && n >= 0 && n <= 65536)
    this.wire = new Uint8Array(n + 24)
  }
}
export class Pool {
  #free: Slot[]
  #busy = new Map<Slot, number>()
  #generation = 0
  constructor(n: number, count: number) {
    valid(Number.isInteger(count) && count > 0 && count <= 128)
    this.#free = Array.from({ length: count }, () => new Slot(n))
  }
  acquire() {
    const slot = this.#free.pop()
    if (!slot) throw Error("full")
    const key = ++this.#generation
    this.#busy.set(slot, key)
    return {
      slot,
      release: () => {
        valid(this.#busy.get(slot) === key)
        this.#busy.delete(slot)
        this.#free.push(slot)
      },
    }
  }
}

const c = dlopen("libc.so.6", {
  posix_memalign: { args: ["ptr", "usize", "usize"], returns: "i32" },
  free: { args: ["ptr"], returns: "void" },
  memcpy: { args: ["ptr", "ptr", "usize"], returns: "ptr" },
}).symbols
function metadata(h: BigUint64Array) {
  const d = new DataView(h.buffer)
  return { id: d.getUint32(8, true), seq: h[0], kind: d.getUint8(18) }
}
function copy(addr: bigint, len: bigint) {
  const b = new Uint8Array(Number(len))
  if (len) c.memcpy(b, Number(addr) as Pointer, len)
  return b
}
let lifetime = 0n
export class Session {
  #storage: Pointer[] = []
  #s!: Pointer
  #i!: Pointer
  #o!: Pointer
  #keys = new Map<number, BigUint64Array>()
  #sending = false
  #accepted = false
  #pending = false
  #alloc([size, alignment]: BigUint64Array) {
    const p = new BigUint64Array(1)
    check(c.posix_memalign(p, alignment < 8n ? 8n : alignment, size))
    const addr = Number(p[0]) as Pointer
    this.#storage.push(addr)
    valid(p[0] % alignment === 0n)
    return addr
  }
  constructor(slots: number) {
    valid(Number.isInteger(slots) && slots >= 1 && slots <= 128)
    const r = new BigUint64Array(2),
      p = new BigUint64Array(1)
    try {
      check(abi.zicomm_session_requirements(slots, r))
      check(abi.zicomm_session_init(this.#alloc(r), r[0], slots, ++lifetime, p))
      this.#s = Number(p[0]) as Pointer
      check(abi.zicomm_ingress_requirements(r))
      check(
        abi.zicomm_ingress_init(
          this.#s,
          this.#alloc(r),
          r[0],
          this.#alloc(new BigUint64Array([65536n, 8n])),
          65536,
          p,
        ),
      )
      this.#i = Number(p[0]) as Pointer
      check(abi.zicomm_egress_requirements(r))
      check(
        abi.zicomm_egress_init(
          this.#s,
          this.#alloc(r),
          r[0],
          this.#alloc(new BigUint64Array([65560n, 8n])),
          65560,
          p,
        ),
      )
      this.#o = Number(p[0]) as Pointer
    } catch (e) {
      this.#free()
      throw e
    }
  }
  #free() {
    for (const p of this.#storage) c.free(p)
    this.#storage = []
  }
  #live() {
    valid(this.#storage.length > 0)
  }
  open(id: number) {
    this.#live()
    idOK(id)
    const k = new BigUint64Array(4)
    check(abi.zicomm_stream_open(this.#s, id, k))
    this.#keys.set(id, k)
  }
  retire(id: number) {
    this.#live()
    valid(!this.#sending && !this.#pending && !this.#accepted)
    const k = this.#keys.get(id)!
    valid(!!k)
    const info = new Uint32Array(2)
    check(abi.zicomm_stream_lookup(this.#s, k, info))
    if (info[1] === 0) check(abi.zicomm_stream_begin_close(this.#s, k))
    if (info[1] <= 1) check(abi.zicomm_stream_finish_close(this.#s, k))
    check(abi.zicomm_stream_retire(this.#s, k))
    this.#keys.delete(id)
    valid(abi.zicomm_stream_lookup(this.#s, k, info) === 4)
  }
  commit(id: number, p: Uint8Array) {
    this.#live()
    const k = this.#keys.get(id)!,
      out = new BigUint64Array(3)
    valid(!!k && !this.#sending)
    check(abi.zicomm_egress_prepare(this.#o, k, 2, 0, p, size(p)))
    const status = abi.zicomm_egress_commit(this.#o, out)
    if (status) {
      check(abi.zicomm_egress_cancel(this.#o))
      check(status)
    }
    this.#sending = true
    return { seq: out[0], wire: copy(out[1], out[2]) }
  }
  sent() {
    this.#live()
    check(abi.zicomm_egress_settle(this.#o))
    this.#sending = false
  }
  feed(b: Uint8Array) {
    this.#live()
    valid(!this.#accepted && !this.#pending)
    const n = new BigUint64Array(1),
      event = new Uint32Array(1)
    check(abi.zicomm_ingress_feed(this.#i, b, size(b, 65560), n, event))
    this.#pending = event[0] === 1
    return { used: Number(n[0]), pending: this.#pending }
  }
  accept() {
    this.#live()
    const h = new BigUint64Array(5)
    const status = abi.zicomm_ingress_accept(this.#i, h)
    if (status) {
      const state = new Uint32Array(1)
      check(abi.zicomm_ingress_state(this.#i, state, new Int32Array(1)))
      this.#pending = state[0] === 1
      check(status)
    }
    this.#pending = false
    this.#accepted = true
    return { ...metadata(h), payload: copy(h[3], h[4]) }
  }
  settle() {
    this.#live()
    check(abi.zicomm_ingress_settle(this.#i))
    this.#accepted = false
  }
  finish() {
    this.#live()
    valid(!this.#pending && !this.#accepted)
    check(abi.zicomm_ingress_finish(this.#i))
  }
  close(failed = false) {
    if (!this.#storage.length) return
    if (this.#sending) {
      check(abi.zicomm_egress_fail(this.#o))
      this.#sending = false
      failed = true
    }
    if (this.#accepted) this.settle()
    // Release accepts both unaccepted and terminally rejected ingress.
    if (this.#pending) {
      this.#pending = false
      failed = true
    }
    check(abi.zicomm_egress_release(this.#o))
    check(abi.zicomm_ingress_release(this.#i))
    for (const id of this.#keys.keys()) this.retire(id)
    const state = new Uint32Array(1)
    check(abi.zicomm_session_state(this.#s, state))
    if (state[0] === 0)
      check(failed ? abi.zicomm_session_fail(this.#s) : abi.zicomm_session_begin_close(this.#s))
    if (!failed && state[0] <= 1) check(abi.zicomm_session_finish_close(this.#s))
    check(abi.zicomm_session_release(this.#s))
    this.#free()
  }
  [Symbol.dispose]() {
    this.close()
  }
}

// Serialized client operations. Hold at most one unread callback and one commitment.
export async function connect(hostname: string, port: number, capacity = 8) {
  const session = new Session(capacity)
  let input: Uint8Array = new Uint8Array(),
    ended = false,
    finished = false,
    closed = false,
    busy = false
  let failure: Error | undefined, wake: (() => void) | undefined, drained: (() => void) | undefined
  let socket: Bun.Socket | undefined
  function close(error?: Error) {
    if (closed) return
    closed = true
    failure = error ?? new Error("Connection closed")
    if (error || busy) socket?.terminate()
    else socket?.end()
    wake?.()
    drained?.()
    session.close(!!error || busy || input.length > 0)
    input = new Uint8Array()
  }
  function eof() {
    ended = true
    wake?.()
    drained?.()
  }
  function checkOpen() {
    if (failure) throw failure
  }
  try {
    socket = await Bun.connect({
      hostname,
      port,
      socket: {
        data(s, b) {
          if (closed) return
          if (input.length || b.length > 1048576) {
            close(Error("Receive limit exceeded"))
            return
          }
          s.pause()
          input = Uint8Array.from(b)
          wake?.()
        },
        drain() {
          drained?.()
        },
        error(_, e) {
          close(e)
        },
        end: eof,
        close: eof,
      },
    })
    checkOpen()
    socket.setNoDelay(true)
  } catch (e) {
    close(e as Error)
    throw e
  }
  return {
    open(id: number) {
      checkOpen()
      valid(!busy && !ended)
      session.open(id)
    },
    async send(id: number, payload: Uint8Array) {
      checkOpen()
      valid(!busy && !ended)
      busy = true
      try {
        const { wire, seq } = session.commit(id, payload)
        let at = 0
        while (at < wire.length) {
          if (ended) throw Error("Peer closed during send")
          const n = socket!.write(wire.subarray(at))
          if (n < 0) throw Error("Socket write failed")
          at += n
          if (at < wire.length) {
            await new Promise<void>((resolve) => {
              drained = resolve
            })
            drained = undefined
            checkOpen()
          }
        }
        session.sent()
        return seq
      } catch (e) {
        close(e as Error)
        throw e
      } finally {
        busy = false
      }
    },
    async recv() {
      checkOpen()
      valid(!busy)
      busy = true
      try {
        for (;;) {
          if (!input.length) {
            if (ended) {
              if (!finished) session.finish()
              finished = true
              return null
            }
            await new Promise<void>((resolve) => {
              wake = resolve
              socket!.resume()
            })
            wake = undefined
            checkOpen()
            continue
          }
          const { used, pending } = session.feed(input.subarray(0, 65560))
          valid(used > 0)
          input = input.subarray(used)
          if (pending) {
            const frame = session.accept()
            session.settle()
            return frame
          }
        }
      } catch (e) {
        close(e as Error)
        throw e
      } finally {
        busy = false
      }
    },
    close() {
      close()
    },
    [Symbol.dispose]() {
      close()
    },
  }
}
