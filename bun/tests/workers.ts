// Each isolate owns its own session. A rendezvous requires both sessions
// to have outstanding commitments before either starts receiving.
import { Session, Native } from "../index"
import assert from "node:assert/strict"
import { isMainThread, parentPort, Worker, workerData } from "node:worker_threads"

if (isMainThread) {
  for (const fixed of [false, true]) {
    const gate = new SharedArrayBuffer(4)
    const workers = [1, 2].map(
      (id) => new Worker(new URL(import.meta.url), { workerData: { id, gate, fixed } }),
    )
    const timeout = setTimeout(() => {
      for (const w of workers) w.terminate()
    }, 15000)
    try {
      await Promise.all(
        workers.map(
          (w) =>
            new Promise<void>((resolve, reject) => {
              let complete = false
              w.on("message", (n) => {
                complete = n === 2000
              })
              w.on("error", reject)
              w.on("exit", (code) => (code === 0 && complete ? resolve() : reject(Error("worker failed"))))
            }),
        ),
      )
      console.log("two independent workers completed 2000 exchanges each")
    } finally {
      clearTimeout(timeout)
    }
  }
} else {
  const { id, gate, fixed } = workerData
  const ready = new Int32Array(gate)
  using session = fixed ? new Native(1) : new Session(1)
  if (session instanceof Session) session.open(1)
  const p = new Uint8Array(4096).fill(id)
  for (let i = 0; i < 2000; i++) {
    const frame = session instanceof Session ? session.commit(1, p) : null
    if (session instanceof Native) session.send(1, p)
    if (i === 0) {
      Atomics.add(ready, 0, 1)
      Atomics.notify(ready, 0)
      if (Atomics.load(ready, 0) === 1) Atomics.wait(ready, 0, 1, 5000)
      assert.equal(Atomics.load(ready, 0), 2)
    }
    if (session instanceof Native) {
      session.local(true)
      session.sent()
      assert.equal(session.seq, BigInt(i))
    } else {
      session.sent()
      assert(session.feed(frame!.wire).pending)
      const f = session.accept()
      assert.equal(f.seq, BigInt(i))
      assert.deepEqual(f.payload, p)
    }
    session.settle()
  }
  if (session instanceof Native) {
    const plan = new Uint32Array([1, 0, 4096, 1, 0, 4096])
    for (let i = 0; i < 100; i++) {
      session.queue(p, plan, 2, 8240)
      session.write({
        write(b: Uint8Array) {
          const meta = session.consume(b)
          assert.equal(meta[1], 2)
          assert.equal(meta[3], 2000 + 2 * i)
          return b.length
        },
      } as Bun.Socket)
    }
  }
  parentPort!.postMessage(2000)
}
