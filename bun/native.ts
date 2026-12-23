import { dlopen, type Pointer } from "bun:ffi"
import { check, valid, idOK, size, dir, backing, length } from "./abi"
const tag = Object.getOwnPropertyDescriptor(
  Object.getPrototypeOf(Uint32Array.prototype),
  Symbol.toStringTag,
)!.get!
const P = "ptr",
  U = "u32",
  R = "i32"
const fn = (...args: ("ptr" | "u32")[]) => ({ args, returns: R }) as const
function loadBridge() {
  return dlopen(dir + "lib/zicomm-bun.so", {
    pack_frames: fn(P, P, U, P, U, P, U, P),
    consume_frames: fn(P, P, U, U, P),
    create: { args: [U, "u64"], returns: P },
    release_host: fn(P, U),
    stage: fn(P, U, P, U),
    cancel_tx: fn(P),
    commit_tx: fn(P, P),
    send_one: fn(P, U, P, U, P),
    export_tx: fn(P, P, U),
    sent: fn(P),
    ingest: fn(P, P, U, P),
    admit: fn(P, P),
    receive_one: fn(P, P, U, P),
    forward_local: fn(P, P, U),
    settled: fn(P),
    read_rx: fn(P, P, U),
    eof_rx: fn(P),
    run_rows: fn(P, U, U, U, P, U, P, U, P, U, P),
  }).symbols
}
let z: ReturnType<typeof loadBridge>

let life = 0n
export class Native {
  #h: Pointer | null
  #m = new BigUint64Array(6)
  #seq = new BigUint64Array(1)
  #active = false
  constructor(count: number) {
    valid(Number.isInteger(count) && count > 0 && count <= 128)
    if (!z)
      try {
        z = loadBridge()
      } catch (cause) {
        throw Error(
          "Cannot load zicomm-bun.so. Rebuild or reinstall the matching bridge and core in " + dir + "lib/",
          { cause },
        )
      }
    this.#h = z.create(count, ++life) as Pointer | null
    if (!this.#h) throw Error("init")
  }
  #live() {
    if (!this.#h) throw Error("disposed")
    return this.#h
  }
  #slab = new Uint8Array(0)
  #cursor = 0
  #end = 0
  #writing = false
  #broken = false
  #tx = new Uint32Array(258)
  #rx = new Uint32Array(642)
  get queued() {
    return this.#end - this.#cursor
  }
  get outbound() {
    return this.#tx
  }
  get inbound() {
    return this.#rx
  }

  // plan triples are stream ID, payload offset, payload length.
  queue(data: Uint8Array, plan: Uint32Array, count: number, bytes: number) {
    valid(
      !this.#broken &&
        !this.queued &&
        !this.#writing &&
        Number.isInteger(count) &&
        count >= 1 &&
        count <= 128,
    )
    valid(Number.isInteger(bytes) && bytes >= 24 && bytes <= 1048576)
    valid(length.call(this.#tx) === 258)
    valid(
      tag.call(plan) === "Uint32Array" &&
        length.call(plan) >= count * 3 &&
        backing.call(plan) instanceof ArrayBuffer,
    )
    valid(backing.call(plan) !== backing.call(this.#tx) && backing.call(data) !== backing.call(this.#tx))
    const n = size(data, 1048576)
    if (this.#slab.length < bytes) this.#slab = new Uint8Array(bytes)
    const code = z.pack_frames(this.#live(), n ? data : null, n, plan, count, this.#slab, bytes, this.#tx)
    this.#cursor = 0
    this.#end = this.#tx[0]
    if (code && code !== 1) this.#broken = true
    check(code)
    return this.#tx
  }

  write(socket: Pick<Bun.Socket, "write">, limit = this.queued) {
    this.#live()
    valid(!this.#broken && this.queued > 0 && !this.#writing)
    valid(Number.isInteger(limit) && limit > 0 && limit <= this.queued)
    this.#writing = true
    try {
      const bytes = socket.write(
        limit === this.#slab.length ? this.#slab : this.#slab.subarray(this.#cursor, this.#cursor + limit),
      )
      valid(Number.isInteger(bytes) && bytes >= 0 && bytes <= limit)
      this.#cursor += bytes
      return bytes
    } finally {
      this.#writing = false
    }
  }

  consume(input: Uint8Array, limit = 128) {
    valid(
      Number.isInteger(limit) && limit >= 1 && limit <= 128 && backing.call(input) !== backing.call(this.#rx),
    )
    valid(length.call(this.#rx) === 642)
    const n = size(input, 1048576)
    check(z.consume_frames(this.#live(), n ? input : null, n, limit, this.#rx))
    return this.#rx
  }
  prepare(id: number, p: Uint8Array) {
    valid(!this.queued)
    idOK(id)
    check(z.stage(this.#live(), id, p, size(p)))
  }
  cancel() {
    check(z.cancel_tx(this.#live()))
  }
  commit() {
    check(z.commit_tx(this.#live(), this.#seq))
    return this.#seq[0]
  }
  send(id: number, p: Uint8Array) {
    valid(!this.queued)
    idOK(id)
    check(z.send_one(this.#live(), id, p, size(p), this.#seq))
    return this.#seq[0]
  }
  wire(b: Uint8Array) {
    check(z.export_tx(this.#live(), b, size(b, 65560)))
  }
  sent() {
    check(z.sent(this.#live()))
  }
  feed(b: Uint8Array, fused = true) {
    check((fused ? z.receive_one : z.ingest)(this.#live(), b, size(b, 65560), this.#m))
    this.#active = fused && this.#m[1] === 1n
    return Number(this.#m[0])
  }
  local(fused: boolean) {
    check(z.forward_local(this.#live(), this.#m, +fused))
    this.#active = fused
  }
  accept() {
    check(z.admit(this.#live(), this.#m))
    this.#active = true
  }
  get active() {
    return this.#active
  }
  get id() {
    valid(this.#active)
    return Number(this.#m[2])
  }
  get seq() {
    valid(this.#active)
    return this.#m[3]
  }
  get length() {
    valid(this.#active)
    return Number(this.#m[4])
  }
  get kind() {
    valid(this.#active)
    return Number(this.#m[5])
  }
  read(b: Uint8Array) {
    check(z.read_rx(this.#live(), b, size(b)))
  }
  settle() {
    check(z.settled(this.#live()))
    this.#active = false
  }
  finish() {
    check(z.eof_rx(this.#live()))
  }
  close(failed = false) {
    valid(!this.#writing)
    failed ||= this.queued > 0
    this.#end = this.#cursor = 0
    const h = this.#h
    if (h) {
      this.#h = null
      this.#active = false
      check(z.release_host(h, +failed))
    }
  }
  [Symbol.dispose]() {
    this.close()
  }
  static run(
    s: Native | null,
    op: number,
    count: number,
    n: number,
    p: Uint8Array,
    w: Uint8Array,
    rows: BigUint64Array,
    progress: Uint32Array,
  ) {
    valid(Number.isInteger(op) && op >= 0 && op <= 3 && Number.isInteger(count) && count > 0 && count <= 128)
    valid(Number.isInteger(n) && n >= 0 && n <= 65536)
    if (s && op === 3) valid(!s.queued)
    const a = size(p, 128 * 65536),
      b = size(w, 128 * 65560)
    valid(rows instanceof BigUint64Array && progress instanceof Uint32Array && length.call(progress) === 4)
    const words = length.call(rows)
    valid(words <= 512 && words >= count * 4)
    const buffers = [p, w, rows, progress].map((x) => backing.call(x))
    valid(buffers.every((x) => x instanceof ArrayBuffer && !x.detached) && new Set(buffers).size === 4)
    if (!z)
      try {
        z = loadBridge()
      } catch (cause) {
        throw Error(
          "Cannot load zicomm-bun.so. Rebuild or reinstall the matching bridge and core in " + dir + "lib/",
          { cause },
        )
      }
    return z.run_rows(
      s ? s.#live() : null,
      op,
      count,
      n,
      a ? p : null,
      a,
      b ? w : null,
      b,
      rows,
      words,
      progress,
    )
  }
}
