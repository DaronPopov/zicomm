import {tsEncode,tsDecode} from "./framing"
import {Session} from "./index"
const [mode,size,count]=Bun.argv.slice(2),len=+size,N=+count
const ts=mode==="ts-tcp"
const raw=mode==="raw",p=new Uint8Array(len),fixed=new Uint8Array(len+24)
const now=Bun.nanoseconds,times=new Float64Array(N)
let j=0,start=0,t=0,sample=-1,cpu=process.cpuUsage(),last=now(),lag=0
const timer=setInterval(()=>{const n=now();lag=Math.max(lag,n-last-1e6);last=n},1)
const watchdog=setTimeout(()=>{throw Error("loop timeout")},30000)
function endpoint(client:boolean){
 const s=new Session(1);s.open(1)
 let tx=0n,rx=0n
 const assembly=new Uint8Array(len+24)
 let offset=0,received=0,wire:Uint8Array|undefined
 function flush(sock:Bun.Socket){
  if(!wire)return
  const amount=sock.write(wire.subarray(offset))
  if(amount<0)throw Error()
  offset+=amount
  if(offset===wire.length){wire=undefined;offset=0;if(!raw&&!ts)s.sent()}
 }
 function send(sock:Bun.Socket){
  if(client){
   if(!j){cpu=process.cpuUsage();last=start=now();lag=0}
   t=now()
  }
  wire=raw?fixed:ts?tsEncode(1,tx++,p):s.commit(1,p).wire
  flush(sock)
 }
 return {
  open(sock:Bun.Socket){if(client)send(sock)},
  drain:flush,
  close(){s.close()},
  error(_:Bun.Socket,e:Error){throw e},
  data(sock:Bun.Socket,b:Buffer){
   if(raw){received+=b.length;if(received<fixed.length)return;received=0}
   else if(ts){
    assembly.set(b,received)
    received+=b.length
    if(received<assembly.length)return
    const f=tsDecode(assembly)
    if(f.id!==1||f.seq!==rx++||f.kind!==2||f.payload.length!==len)throw Error()
    received=0
   }else{
    const part=s.feed(b)
    if(part.used!==b.length)throw Error()
    if(!part.pending)return
    if(s.accept().payload.length!==len)throw Error()
    s.settle()
   }
   if(client){
    times[j++]=now()-t
    if(j===N){
     const elapsed=now()-start,u=process.cpuUsage(cpu)
     times.sort()
     if(sample>=0)console.log(["Bun",mode,len,N,elapsed,times[N/2],times[N*.95],times[N*.99],100000*(u.user+u.system)/elapsed,process.resourceUsage().maxRSS,lag].join(","))
     j=0
     if(++sample===5){clearInterval(timer);clearTimeout(watchdog);server.stop();sock.end();return}
    }
   }
   send(sock)
  }
 }
}
const hostname="127.0.0.1"
const server=Bun.listen({hostname,port:0,socket:endpoint(false)})
await Bun.connect({hostname,port:server.port,socket:endpoint(true)})
