// Each isolate owns its own session. A rendezvous requires both sessions
// to have outstanding commitments before either starts receiving.
import {Session} from "./index"
import assert from "node:assert/strict"
import {isMainThread,parentPort,Worker,workerData} from "node:worker_threads"

if (isMainThread) {
 const gate=new SharedArrayBuffer(4)
 const workers=[1,2].map(id=>new Worker(new URL(import.meta.url),{workerData:{id,gate}}))
 const timeout=setTimeout(()=>{for(const w of workers)w.terminate()},15000)
 try {
  await Promise.all(workers.map(w=>new Promise<void>((resolve,reject)=>{
   let complete=false
   w.on("message",n=>{complete=n===2000})
   w.on("error",reject)
   w.on("exit",code=>code===0&&complete?resolve():reject(Error("worker failed")))
  })))
  console.log("two independent workers completed 2000 exchanges each")
 } finally {clearTimeout(timeout)}
} else {
 const {id,gate}=workerData
 const ready=new Int32Array(gate)
 using session=new Session(1)
 session.open(1)
 const p=new Uint8Array(4096).fill(id)
 for(let i=0;i<2000;i++){
  const {wire}=session.commit(1,p)
  if(i===0){
   Atomics.add(ready,0,1)
   Atomics.notify(ready,0)
   if(Atomics.load(ready,0)===1)Atomics.wait(ready,0,1,5000)
   assert.equal(Atomics.load(ready,0),2)
  }
  session.sent()
  assert(session.feed(wire).pending)
  const f=session.accept()
  assert.equal(f.seq,BigInt(i))
  assert.deepEqual(f.payload,p)
  session.settle()
 }
 parentPort!.postMessage(2000)
}
