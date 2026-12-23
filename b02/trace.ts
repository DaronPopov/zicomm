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

// Single DATA frame across two real Bun sockets, with application byte counts.
for(const n of [64,65536]){
 const hostname="127.0.0.1",p=new Uint8Array(n).fill(91),wire=new Uint8Array(n+24)
 using tx=new Native(1)
 using rx=new Native(1)
 const done=Promise.withResolvers<void>()
 let offset=0,received=0
 const timeout=setTimeout(()=>done.reject(Error("missing exchange")),5000)
 const server=Bun.listen({hostname,port:0,socket:{
  data(sock,b){
   console.error("socket input",b.length)
   received+=rx.feed(b)
   if(rx.active){
    if(rx.id!==1||rx.seq!==0n||rx.length!==n||received!==wire.length)throw Error()
    rx.settle();rx.finish();sock.end()
   }
  }
 }})
 function write(sock:Bun.Socket){
  if(offset===wire.length)return
  const sent=sock.write(wire.subarray(offset))
  console.error("socket accepted",sent)
  if(sent<0)throw Error("write")
  offset+=sent
  if(offset===wire.length)tx.sent()
 }
 try{
  globalThis.calls=ct=0
  console.error("start TCP",n)
  globalThis.counting=true
  tx.send(1,p);tx.wire(wire)
  await Bun.connect({hostname,port:server.port,socket:{
   open:write,drain:write,data(){throw Error("unexpected")},
   close(){done.resolve()},error(_,e){done.reject(e)}
  }})
  await done.promise
  if(offset!==wire.length||received!==wire.length)throw Error("short")
  globalThis.counting=false
  console.error("calls including EOF",globalThis.calls,"explicit views",ct)
 }finally{clearTimeout(timeout);server.stop(true)}
}
