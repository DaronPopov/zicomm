import {isMainThread,Worker,parentPort} from "node:worker_threads"
import {dlopen} from "bun:ffi"
import {Native} from "../index"
import {header,emit,now} from "./measure"
if(!isMainThread){
 const a=dlopen("./zig-out/probe.so",{setup:{args:[],returns:"i32"},finish:{args:[],returns:"void"},moveBytes:{args:["u32","ptr","u32","ptr","ptr"],returns:"i32"}}).symbols
 const buffer=new Uint8Array(262144),plan=new Uint32Array(384),data=new Uint8Array(65536),stats=new Uint32Array(5)
 let pair:Native[]=[],ordinal=0
 parentPort!.on("message",([n,m,w,command])=>{
 if(command===1){if(a.setup())throw Error("pair");pair=[new Native(m),new Native(m)];ordinal=0}
 if(command===2){for(const p of pair)p.close();a.finish();parentPort!.postMessage(null);return}
 stats.fill(0)
 for(let j=0;j<w;){
 const k=Math.min(w-j,Math.floor(262144/(n+24)))
 for(let r=0;r<k;r++){plan[3*r]=(ordinal+r)%m+1;plan[3*r+2]=n}
 for(let i=0;i<2;i++){
 const tx=pair[i],rx=pair[1-i]
 const meta=tx.queue(data,plan,k,k*(n+24))
 for(let r=0;r<k;r++)if(meta[2+r*2]!==Math.floor((ordinal+r)/m)||meta[3+r*2])throw Error("tx")
 const used=tx.write({write(b:Uint8Array){return a.moveBytes(i,b,b.length,buffer,stats)}} as Bun.Socket)
 const rows=rx.consume(buffer.subarray(0,used))
 stats[3]+=3
 if(rows[0]!==used||rows[1]!==k)throw Error("count")
 for(let r=0;r<k;r++){const o=2+5*r;if(rows[o]!==plan[r*3]||rows[o+1]!==Math.floor((ordinal+r)/m)||rows[o+2]||rows[o+3]!==n||rows[o+4]!==2)throw Error("rx")}
 }
 ordinal+=k;j+=k
 }
 stats[4]=ordinal;parentPort!.postMessage(stats)
 })
}else{
 const worker=new Worker(new URL(import.meta.url))
 console.log(header+",writes,reads,polls,calls,callbacks")
 let last=now(),lag=0
 const tick=setInterval(()=>{const t=now();lag=Math.max(lag,t-last-1e6);last=t},1)
 const submit=(input:number[])=>new Promise<any>(resolve=>{worker.once("message",resolve);worker.postMessage(input)})
 try{
 for(const n of [64,65536])for(const m of [1,8])for(const w of [1,16,128]){
 const N=4096,times=new Float64Array(N)
 let expected=0
 for(let r=-1;r<5;r++){
 const cpu=process.cpuUsage(),start=now();last=start;lag=0
 let writes=0,reads=0,polls=0,calls=0
 for(let i=0;i<N;i+=w){
 const t=now(),result=await submit([n,m,w,+!expected])
 if(result[4]!== (expected+=w))throw Error("progress")
 times.fill(now()-t,i,i+w);writes+=result[0];reads+=result[1];polls+=result[2];calls+=result[3]
 }
 if(r>=0)emit("worker",n,m,w,r,N,now()-start,times,process.cpuUsage(cpu),lag,0,[writes,reads,polls,calls,N/w])
 }
 await submit([n,m,w,2])
 }
 }finally{clearInterval(tick);await worker.terminate()}
}
