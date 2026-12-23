import {workload} from "./measure"
import {Native} from "./native"
let ct=0
for(const name of ["Uint8Array","BigUint64Array","Uint32Array","DataView"]){
 const C=globalThis[name]
 globalThis[name]=new Proxy(C,{construct(t,a){if(globalThis.counting)ct++;return Reflect.construct(t,a)}})
}
function sample(mode:string,n:number,op:()=>void){
 globalThis.calls=ct=0
 console.error("start",mode,n)
 globalThis.counting=true
 op()
 globalThis.counting=false
 console.error("calls",globalThis.calls,"explicit views",ct)
}
for(const n of [0,1,64,256,1024,4096,16384,65536]){
 for(const mode of ["codec-old","codec-reuse","old","persistent","borrow","fused","both","reference","batch-session"]){
  const w=workload(mode,n,1,mode==="batch-session"?4:1)
  sample(mode,n,()=>w.run(0))
  w.close()
 }
 using s=new Native(1)
 const p=new Uint8Array(n),wire=new Uint8Array(n+24)
 sample("socket-handoff",n,()=>{
  s.send(1,p);s.wire(wire);s.sent()
  s.feed(wire);s.settle()
 })
}
