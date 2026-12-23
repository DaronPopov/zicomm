import assert from "node:assert/strict"
import { Native, Pool, encode, decode } from "../index"
import { Reference, advance } from "../benchmarks/reference"
const max = 0xffffffffffffffffn
const p = new Uint8Array([1, 2, 255])
function exercise(n: number) {
  using a = new Native(n)
  using b = new Reference(n)
  const keys = Array.from({ length: n }, (_, i) => b.open(i + 1))
  for (let j = 0; j < 8; j++) {
    const len = [0, 1, 64, 256, 1024, 4096, 16384, 65536][j]
    const w = new Uint8Array(len + 24),
      v = new Uint8Array(len + 24),
      out = new Uint8Array(len)
    for (let id = 1; id <= n; id++) {
      const payload = new Uint8Array(len).fill(id + j)
      assert.equal(a.send(id, payload), BigInt(j))
      assert.equal(b.send(keys[id - 1], payload), BigInt(j))
      if (id === 1) Bun.gc(true)
      a.wire(w)
      b.wire(v)
      assert.deepEqual(w, v)
      assert.deepEqual(w, encode(id, BigInt(j), payload))
      w.fill(0)
      a.wire(w)
      assert.deepEqual(w, v)
      a.sent()
      b.sent()
      for (const s of [a, b]) {
        for (let off = 0; off < w.length;) {
          const part = w.subarray(off, off + 997)
          assert.equal(s.feed(part), part.length)
          off += part.length
        }
        assert(s.active)
        assert.equal(s.seq, BigInt(j))
        assert.equal(s.id, id)
        assert.throws(() => s.feed(w))
        assert.throws(() => s.finish())
        if (id === 1) Bun.gc(true)
        s.read(out)
        assert.deepEqual(out, payload)
        s.settle()
        assert.throws(() => s.read(out))
        assert.throws(() => s.settle())
      }
    }
  }
  a.finish()
  b.finish()
}
for (const n of [1, 8, 32, 128]) exercise(n)
const pool = new Pool(3, 1),
  a = pool.acquire()
assert.throws(() => pool.acquire())
const c = a.slot.codec,
  w = a.slot.wire
c.encode(1, max, p, w)
Bun.gc(true)
assert.equal(c.decode(w), max)
assert.throws(() => c.encode(1, max + 1n, p, w))
assert.throws(() => c.encode(1, 0n, p, w.subarray(1)))
assert.throws(() => c.encode(1, 0n, w.subarray(24), w))
assert.throws(() => c.decode(new Uint8Array(new SharedArrayBuffer(24))))
a.release()
const next = pool.acquire()
assert.throws(a.release)
next.release()
assert.throws(() => advance(advance(max)))
using ref = new Reference(1)
const k = ref.open(1)
assert.throws(() => ref.open(2))
ref.retire(k)
assert.throws(() => ref.send(k, p))
assert.throws(() => ref.send({ id: 2 }, p))
const x = ref.open(2)
ref.prepare(x, p)
ref.cancel()
assert.equal(ref.send(x, p), 0n)
ref.sent()
assert.throws(() => ref.feed(encode(2, 1n, p)))
for (let i = 0; i < 1000; i++) {
  const s = new Native(1)
  s.prepare(1, p)
  s.cancel()
  assert.equal(s.send(1, p), 0n)
  assert.throws(() => s.send(1, p))
  if (i % 2) {
    s.local(true)
    s.sent()
    if (i % 25 === 1) Bun.gc(true)
  }
  s.close(true)
  s.close()
  assert.throws(() => s.send(1, p))
}
for (const bad of [encode(1, 1n, p), new Uint8Array(24)]) {
  using s = new Native(1)
  assert.throws(() => s.feed(bad))
}
for (const count of [1, 2, 4, 8, 16, 32, 64, 128]) {
  using s = new Native(2)
  const rows = new BigUint64Array(4 * count),
    progress = new Uint32Array(4)
  const data = new Uint8Array(3 * count),
    wire = new Uint8Array(27 * count)
  for (let i = 0; i < count; i++) {
    rows[i * 4] = BigInt(1 + (i % 2))
    rows[i * 4 + 1] = max
    data.set(p, i * 3)
  }
  const run = (op: number) => Native.run(s, op, count, 3, data, wire, rows, progress)
  assert.throws(() => Native.run(s, 0, 129, 3, data, wire, rows, progress))
  assert.equal(Native.run(s, 0, count, 3, data, wire.subarray(1), rows, progress), 1)
  assert.equal(run(0), 0)
  assert.equal(run(1), 0)
  assert.equal(decode(wire.subarray(0, 27)).seq, max)
  const mid = count >> 1
  wire[mid * 27] = 0
  assert.equal(run(1), 7)
  assert.equal(progress[0], mid)
  assert.equal(run(2), 0)
  rows[4 * mid] = 3n
  assert.equal(run(3), 1)
  assert.deepEqual([...progress], [mid, 1, mid, mid])
  assert.equal(s.send(1, p), BigInt(Math.ceil(mid / 2)))
  assert(run(3))
  s.local(true)
  s.sent()
  assert(run(3))
  s.settle()
  rows[4 * mid] = BigInt(1 + (mid % 2))
  assert.equal(run(3), 0)
  assert.deepEqual([...progress], [count, 0, count, count])
}

console.log("workspace, lifecycle, GC, sequence bounds and batch progress passed")
{
  // Stream 2 already sent externally. Local ingress still expects zero.
  using s = new Native(2)
  s.send(2, p)
  s.sent()
  const rows = new BigUint64Array([1n, 0n, 0n, 0n, 2n, 0n, 0n, 0n, 1n, 0n, 0n, 0n])
  const progress = new Uint32Array(4)
  assert.equal(Native.run(s, 3, 3, 1, p, new Uint8Array(0), rows, progress), 6)
  assert.deepEqual([...progress], [1, 5, 2, 1])
  assert.equal(rows[5], 1n)
  assert.throws(() => s.send(1, p))
  console.log("mid-batch sequence failure retained committed row")
}
{
  using s = new Native(1)
  const input = p.slice(),
    out = new Uint8Array(3)
  s.prepare(1, input)
  input.fill(0)
  s.commit()
  assert.throws(() => s.wire(out))
  s.local(false)
  s.sent()
  s.accept()
  assert.throws(() => s.read(out.subarray(1)))
  s.read(out)
  s.settle()
  assert.deepEqual(out, p)
  const both = new Uint8Array([...encode(1, 1n, p), ...encode(1, 2n, p)])
  const used = s.feed(both)
  assert.equal(used, 27)
  s.settle()
  assert.equal(s.feed(both.subarray(used)), 27)
  s.settle()
  s.finish()
  console.log("snapshot, bounds and suffix passed")
}
{
  using tx = new Native(2),
    rx = new Native(2)
  const data = p.slice(),
    plan = new Uint32Array([1, 0, 3, 2, 1, 2, 1, 0, 0])
  const expected = new Uint8Array([
    ...encode(1, 0n, p),
    ...encode(2, 0n, p.subarray(1)),
    ...encode(1, 1n, p.subarray(0, 0)),
  ])
  assert.throws(() => tx.queue(data, plan, 3, 76))
  assert.deepEqual([...tx.queue(data, plan, 3, 77).slice(0, 8)], [77, 3, 0, 0, 0, 0, 1, 0])
  data.fill(0)
  const actual: number[] = []
  for (const k of [0, -1, 29, 1, 47]) {
    assert.throws(() => tx.send(1, p))
    assert.throws(() => tx.queue(data, plan, 3, 77))
    Bun.gc(true)
    const write = () =>
      tx.write({
        write(b: Uint8Array) {
          assert.throws(() => tx.close())
          if (k > 0) actual.push(...b.subarray(0, k))
          return k
        },
      } as Bun.Socket)
    if (k < 0) assert.throws(write)
    else assert.equal(write(), k)
  }
  assert.deepEqual(actual, [...expected])
  assert.equal(rx.consume(expected.subarray(0, 5))[0], 5)
  assert.equal(rx.consume(expected.subarray(5, 25))[1], 0)
  assert.deepEqual([...rx.consume(expected.subarray(25), 1).slice(0, 7)], [2, 1, 1, 0, 0, 3, 2])
  assert.equal(rx.consume(expected.subarray(27))[1], 2)
  using bad = new Native(2)
  assert.throws(() => bad.consume(new Uint8Array([...expected.slice(0, 27), ...expected.slice(0, 27)])))
  assert.equal(bad.inbound[1], 1)
  bad.close(true)
  using held = new Native(1)
  held.feed(expected.subarray(0, 27))
  assert.throws(() => held.consume(expected))
  Bun.gc(true)
  const out = new Uint8Array(3)
  held.read(out)
  assert.deepEqual(out, p)
  held.close(true)
}

{
  const slab = new Uint8Array(54)
  using ref = new Reference(1, slab)
  const k = ref.open(1)
  for (let i = 0; i < 2; i++) {
    ref.send(k, p, i * 27)
    ref.sent()
    assert.deepEqual(slab.subarray(i * 27, i * 27 + 27), encode(1, BigInt(i), p))
  }
}
