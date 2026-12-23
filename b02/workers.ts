import {Worker,isMainThread,parentPort,workerData} from "node:worker_threads"
import {workload,now,emit,sizes,streams} from "./measure"
if(!isMainThread){
 const gate=new Int32Array(workerData)
 parentPort!.on("message",([mode,n,m,N])=>{
  const w=workload(mode,n,m,1)
  for(let i=0;i<N;i++)w.run(i)
  const times=new Float64Array(N)
  for(let r=0;r<5;r++){
   Atomics.add(gate,0,1);Atomics.notify(gate,0)
   const mark=2*(r+1)
   if(gate[0]<mark)Atomics.wait(gate,0,mark-1,5000)
   if(gate[0]<mark)throw Error("barrier")
   const start=performance.now()
   for(let i=0;i<N;i++){const t=now();w.run(i);times[i]=now()-t}
   parentPort!.postMessage([r,start,performance.now(),times])
  }
  w.close()
 })
}else{
 console.log("mode,bytes,streams,batch,trial,N,elapsed_ns,p50_ns,p95_ns,p99_ns,cpu_pct,rss_KiB,lag_ns,form_ns")
 const gate=new Int32Array(new SharedArrayBuffer(4))
 const workers=[1,2].map(()=>new Worker(new URL(import.meta.url),{workerData:gate.buffer}))
 for(const n of sizes)for(const m of streams)for(const mode of ["old","both","reference"]){
  const N=n>=16384?512:5000
  gate[0]=0
  const all=await Promise.all(workers.map(w=>new Promise<any[]>((resolve,reject)=>{
   const rows:any[]=[]
   const timer=setTimeout(()=>reject(Error("timeout")),20000)
   function receive(row:any[]){
    rows.push(row)
    if(rows.length===5){clearTimeout(timer);w.off("message",receive);resolve(rows)}
   }
   w.on("message",receive);w.postMessage([mode,n,m,N])
  })))
  for(let r=0;r<5;r++){
   const [a,b]=all.map(x=>x[r]),times=new Float64Array(2*N)
   times.set(a[3]);times.set(b[3],N)
   const dt=(Math.max(a[2],b[2])-Math.min(a[1],b[1]))*1e6
   emit(mode,n,m,2,r,2*N,dt,times,{user:NaN,system:NaN},NaN)
  }
 }
 await Promise.all(workers.map(w=>w.terminate()))
}
