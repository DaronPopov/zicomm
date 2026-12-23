import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads"
import { workload, now, emit, sizes, streams, header } from "./measure"
const clock = () => Number(process.hrtime.bigint())
if (!isMainThread) {
  const gate = new Int32Array(workerData)
  let w: ReturnType<typeof workload>, times: Float64Array
  parentPort!.on("message", (args) => {
    if (args === "close") {
      w.close()
      parentPort!.postMessage("closed")
      return
    }
    if (args) {
      w?.close()
      const [mode, n, m, N] = args
      w = workload(mode, n, m, 1)
      times = new Float64Array(N)
      for (let i = 0; i < N; i++) w.run(i)
      parentPort!.postMessage("ready")
    } else {
      Atomics.add(gate, 0, 1)
      Atomics.notify(gate, 0)
      if (gate[0] === 1) Atomics.wait(gate, 0, 1, 5000)
      if (gate[0] !== 2) throw Error("barrier")
      const start = clock()
      for (let i = 0; i < times.length; i++) {
        const t = now()
        w.run(i)
        times[i] = now() - t
      }
      parentPort!.postMessage([start, clock(), times])
    }
  })
} else {
  console.log(header)
  const gate = new Int32Array(new SharedArrayBuffer(4))
  const workers = [1, 2].map(() => new Worker(new URL(import.meta.url), { workerData: gate.buffer }))
  function exchange(args: any) {
    return Promise.all(
      workers.map(
        (w) =>
          new Promise<any>((resolve, reject) => {
            const timer = setTimeout(() => reject(Error("timeout")), 20000)
            w.once("message", (msg) => {
              clearTimeout(timer)
              resolve(msg)
            })
            w.postMessage(args)
          }),
      ),
    )
  }
  for (const n of sizes)
    for (const m of streams)
      for (const mode of ["owned", "both", "reference"]) {
        const N = n >= 16384 ? 512 : 5000
        await exchange([mode, n, m, N])
        for (let r = 0; r < 5; r++) {
          gate[0] = 0
          const tick = Bun.sleep(1).then(now),
            start = now(),
            cpu = process.cpuUsage()
          const [a, b] = await exchange(null)
          const elapsed = now() - start,
            u = process.cpuUsage(cpu)
          const dt = Math.max(a[1], b[1]) - Math.min(a[0], b[0])
          const times = new Float64Array(2 * N)
          times.set(a[2])
          times.set(b[2], N)
          // CPU window includes message delivery, throughput excludes it.
          emit(
            mode,
            n,
            m,
            2,
            r,
            2 * N,
            dt,
            times,
            { user: (u.user * dt) / elapsed, system: (u.system * dt) / elapsed },
            Math.max(0, (await tick) - start - 1e6),
          )
        }
      }
  await exchange("close")
  await Promise.all(workers.map((w) => w.terminate()))
}
