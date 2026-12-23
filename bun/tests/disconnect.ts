import { Native } from "../index"
import assert from "node:assert/strict"
const hostname = "127.0.0.1"
for (const packed of [false, true]) {
  const { promise, resolve, reject } = Promise.withResolvers<void>()
  const guard = setTimeout(() => reject(Error("timeout")), 5000)
  const s = new Native(1)
  const listener = Bun.listen({
    hostname,
    port: 0,
    socket: {
      data(sock) {
        sock.terminate()
      },
    },
  })
  try {
    await Bun.connect({
      hostname,
      port: listener.port,
      socket: {
        open(sock) {
          if (packed) {
            s.queue(new Uint8Array(65536), new Uint32Array([1, 0, 65536]), 1, 65560)
            assert.equal(s.write(sock, 23), 23)
            return
          }
          s.send(1, new Uint8Array(65536))
          const w = new Uint8Array(65560)
          s.wire(w)
          assert.equal(sock.write(w.subarray(0, 23)), 23)
        },
        data() {
          reject(Error("unexpected"))
        },
        close() {
          s.close(true)
          assert.throws(() => s.sent())
          resolve()
        },
        error() {
          /* close owns the outstanding commitment */
        },
      },
    })
    await promise
    console.log("peer disconnect after 23 bytes, commitment failed and host retired")
  } finally {
    clearTimeout(guard)
    listener.stop(true)
    s.close(true)
  }
}
