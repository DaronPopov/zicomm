import { size, valid } from "../abi"
const max = 0xffffffffffffffffn
export function advance(x: bigint) {
  valid(x <= max)
  return x + 1n
}
type Key = { id: number }
type Slot = { key: Key; tx: bigint; rx: bigint }
export class Reference {
  #slots = new Map<number, Slot>()
  #last = 0
  #closed = false
  #failed = false
  #ended = false
  #tx: Uint8Array
  #at = 0
  #rx = new Uint8Array(65560)
  #out: DataView
  #in = new DataView(this.#rx.buffer)
  #sending = false
  #prepared?: Slot
  #bytes = 0
  #used = 0
  #need = 24
  #accepted = false
  #cap: number
  constructor(cap: number, tx = new Uint8Array(65560)) {
    this.#tx = tx
    this.#out = new DataView(tx.buffer, tx.byteOffset, tx.length)
    valid(Number.isInteger(cap) && cap > 0 && cap <= 128)
    this.#cap = cap
  }
  #live() {
    valid(!this.#failed && !this.#closed)
  }
  open(id: number) {
    this.#live()
    valid(this.#slots.size < this.#cap && Number.isInteger(id) && id > this.#last && id <= 0xffffffff)
    this.#last = id
    const key = Object.freeze({ id })
    this.#slots.set(id, { key, tx: 0n, rx: 0n })
    return key
  }
  #lookup(k: Key) {
    this.#live()
    const s = this.#slots.get(k.id)
    if (!s || s.key !== k) throw Error("stale")
    return s
  }
  retire(k: Key) {
    this.#lookup(k)
    valid(!this.#sending && !this.#prepared && !this.#accepted)
    this.#slots.delete(k.id)
  }
  prepare(k: Key, p: Uint8Array, at = 0) {
    valid(Number.isInteger(at) && at >= 0 && at + p.length + 24 <= this.#tx.length)

    const s = this.#lookup(k),
      n = size(p)
    valid(!this.#sending && !this.#prepared)
    this.#at = at
    const d = this.#out
    d.setUint32(at + 0, 0x5a434f4d)
    d.setUint16(at + 4, 1)
    d.setUint16(at + 6, 512)
    d.setUint32(at + 8, k.id)
    d.setUint32(at + 20, n)
    this.#tx.set(p, at + 24)
    this.#prepared = s
    this.#bytes = n + 24
  }
  cancel() {
    this.#live()
    valid(!!this.#prepared)
    this.#prepared = undefined
  }
  commit() {
    this.#live()
    const s = this.#prepared!
    valid(!!s)
    const seq = s.tx
    if (seq > max) {
      this.#failed = true
      throw Error("exhausted")
    }
    s.tx = advance(seq)
    this.#out.setBigUint64(this.#at + 12, seq)
    this.#prepared = undefined
    this.#sending = true
    return seq
  }
  send(k: Key, p: Uint8Array, at = 0) {
    this.prepare(k, p, at)
    return this.commit()
  }
  wire(b: Uint8Array) {
    this.#live()
    valid(this.#sending && size(b, 65560) >= this.#bytes)
    b.set(this.#tx.subarray(this.#at, this.#at + this.#bytes))
  }
  sent() {
    this.#live()
    valid(this.#sending)
    this.#sending = false
  }
  local() {
    valid(this.#sending && this.#used === 0)
    this.feed(this.#tx.subarray(this.#at, this.#at + this.#bytes))
  }
  feed(b: Uint8Array) {
    this.#live()
    valid(!this.#accepted && !this.#ended)
    const n = size(b, 65560)
    let used = 0
    while (used < n) {
      const take = Math.min(n - used, this.#need - this.#used)
      this.#rx.set(take === n ? b : b.subarray(used, used + take), this.#used)
      used += take
      this.#used += take
      if (this.#used !== this.#need) break
      const d = this.#in
      if (this.#need === 24) {
        if (
          d.getUint32(0) !== 0x5a434f4d ||
          d.getUint16(4) !== 1 ||
          d.getUint8(6) < 1 ||
          d.getUint8(6) > 3 ||
          d.getUint8(7) ||
          !d.getUint32(8) ||
          d.getUint32(20) > 65536
        ) {
          this.#failed = true
          throw Error("frame")
        }
        this.#need += d.getUint32(20)
        if (this.#need > 24) continue
      }
      const s = this.#slots.get(d.getUint32(8))
      if (!s || s.rx !== d.getBigUint64(12)) {
        this.#failed = true
        throw Error("sequence")
      }
      s.rx = advance(s.rx)
      this.#accepted = true
      break
    }
    return used
  }
  get active() {
    return this.#accepted
  }
  get id() {
    valid(this.#accepted)
    return this.#in.getUint32(8)
  }
  get seq() {
    valid(this.#accepted)
    return this.#in.getBigUint64(12)
  }
  get kind() {
    valid(this.#accepted)
    return this.#in.getUint8(6)
  }
  get length() {
    valid(this.#accepted)
    return this.#need - 24
  }
  read(b: Uint8Array) {
    valid(size(b) >= this.length)
    b.set(this.#rx.subarray(24, this.#need))
  }
  settle() {
    this.#live()
    valid(this.#accepted)
    this.#accepted = false
    this.#used = 0
    this.#need = 24
  }
  finish() {
    this.#live()
    valid(!this.#accepted && !this.#used)
    this.#ended = true
  }
  close() {
    this.#slots.clear()
    this.#accepted = false
    this.#closed = true
  }
  [Symbol.dispose]() {
    this.close()
  }
}
