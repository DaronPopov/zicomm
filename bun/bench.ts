import {tsEncode,tsDecode} from "./framing"
import {Session,version,encode,decode} from "./index"
const [mode,size,count]=Bun.argv.slice(2),len=+size,N=+count
const p=new Uint8Array(len)
if(!Buffer.from(tsEncode(1,42n,p)).equals(encode(1,42n,p)))throw Error()
const s=new Session(1);s.open(1)
const now=Bun.nanoseconds,times=new Float64Array(N)
function op(j:number){
 if(mode==="version"){if(version()!==0x01010000)throw Error();return}
 if(mode==="session"){
  const m=s.commit(1,p)
  s.feed(m.wire);s.sent()
  const f=s.accept();s.settle()
  if(f.seq!==m.seq||f.payload.length!==len)throw Error()
 }else{
  const seq=BigInt(j)
  const f=mode==="ts"?tsDecode(tsEncode(1,seq,p)):decode(encode(1,seq,p))
  if(f.seq!==seq||f.payload.length!==len)throw Error()
 }
}
for(let sample=-1;sample<5;sample++){
 const tick=Bun.sleep(1).then(()=>now())
 const cpu=process.cpuUsage(),start=now()
 for(let j=0;j<N;j++){const t=now();op(j);times[j]=now()-t}
 const elapsed=now()-start,u=process.cpuUsage(cpu),lag=Math.max(0,(await tick)-start-1e6)
 times.sort()
 if(sample>=0)console.log([mode==="ts"?"TS":"Bun",mode==="ts"?"codec":mode,len,N,elapsed,times[N/2],times[N*.95],times[N*.99],100000*(u.user+u.system)/elapsed,process.resourceUsage().maxRSS,lag].join(","))
}
s.close()
