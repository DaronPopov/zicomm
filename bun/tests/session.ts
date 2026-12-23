import { connect, Session, Codec, encode, decode, version } from "../index"
import { transfer } from "../examples/tcp"
import assert from "node:assert/strict"
const golden = Buffer.from("5a434f4d00010200012345670123456789abcdef0000000300ff42", "hex")
const p = golden.subarray(24)
assert(golden.equals(encode(0x1234567, 0x123456789abcdefn, p)))
const hello = Buffer.from("5a434f4d0001010000000001000000000000000000000000", "hex")
assert(hello.equals(encode(1, 0n, new Uint8Array(), undefined, 1)))
const codec = new Codec(),
  unaligned = new Uint8Array(28).subarray(1)
codec.encode(0x1234567, 0x123456789abcdefn, p, unaligned)
assert(golden.equals(unaligned))
assert.equal(codec.decode(hello), 0n)
assert.equal(codec.kind, 1)
const w = encode(1, 0xffffffffffffffffn, p, new Uint8Array(28).subarray(1))
assert.equal(decode(w).seq, 0xffffffffffffffffn)
assert.throws(() => encode(0, 0n, p))
assert.throws(() => encode(1, 1n << 64n, p))
assert.throws(() => encode(1, 0n, p, new Uint8Array(26)))
assert.throws(() => encode(1, 0n, new Uint8Array(65537)))
assert.throws(() => decode(w.subarray(1)))
assert.throws(() => encode(1, 0n, w.subarray(24), w))
for (let i = 0; i < 1000; i++) {
  const s = new Session(1)
  s.open(1)
  assert.throws(() => s.open(2))
  const b = new Uint8Array(65536).fill(42)
  const { wire } = s.commit(1, b)
  b.fill(1)
  if (i % 50 === 0) Bun.gc(true)
  assert.equal(wire[24], 42)
  s.sent()
  assert(s.feed(wire).pending)
  wire.fill(0)
  const f = s.accept()
  s.settle()
  s.retire(1)
  assert.throws(() => s.commit(1, p))
  s.close()
  s.close()
  assert.throws(() => s.open(2))
  assert.equal(f.payload[0], 42)
}
await Promise.all(
  [41131, 41132, 41133].flatMap((port) => [transfer(true, port, 32), transfer(false, port, 32)]),
)
console.log(version().toString(16), "golden, ownership, 1000 cycles, three simultaneous pairs passed")
for (const mode of ["sequence", "malformed", "pending", "committed"]) {
  const s = new Session(1)
  s.open(1)
  if (mode === "committed") s.commit(1, p)
  else if (mode === "malformed") assert.throws(() => s.feed(new Uint8Array(24)))
  else {
    s.feed(encode(1, 9n, p))
    if (mode === "sequence") assert.throws(() => s.accept(), /status 6$/)
  }
  s.close(true)
  assert.throws(() => s.open(2))
}

{
  const hostname = "127.0.0.1"
  const server = Bun.listen({
    hostname,
    port: 0,
    socket: {
      data(s, b) {
        assert.equal(s.write(b), b.length)
      },
    },
  })
  try {
    using client = await connect(hostname, server.port, 2)
    client.open(1)
    client.open(2)
    for (const n of [0, 3, 65536]) {
      const bytes = new Uint8Array(n).fill(255)
      for (const id of [1, 2]) await client.send(id, bytes)
      for (const id of [1, 2]) {
        const f = await client.recv()
        assert.equal(f?.id, id)
        assert.deepEqual(f?.payload, bytes)
      }
    }
    const waiting = client.recv()
    await assert.rejects(client.recv())
    client.close()
    await assert.rejects(waiting, /closed/)
  } finally {
    server.stop(true)
  }
  await assert.rejects(connect(hostname, server.port))
}
for (const truncate of [false, true]) {
  const hostname = "127.0.0.1"
  const server = Bun.listen({
    hostname,
    port: 0,
    socket: {
      open(s) {
        s.end(truncate ? "ZCO" : "")
      },
      data() {},
    },
  })
  try {
    using client = await connect(hostname, server.port)
    if (truncate) await assert.rejects(client.recv(), /status 7/)
    else {
      assert.equal(await client.recv(), null)
      assert.equal(await client.recv(), null)
    }
  } finally {
    server.stop(true)
  }
}
