import {dlopen,type Pointer} from "bun:ffi"
import {signatures} from "../bun/signatures"
const dir=process.env.B02_DIR||import.meta.dir+"/../zig-out/"
const abi=dlopen(process.env.ZICOMM_LIB||dir+"lib/libzicomm.so",signatures).symbols
if(abi.zicomm_abi_version()!==0x01010000)throw Error("ABI")
const P="ptr",U="u32",R="i32"
const fn=(...args:("ptr"|"u32")[])=>({args,returns:R} as const)
const z=dlopen(dir+"b02.so",{
 create:{args:[U,"u64"],returns:P},
 release_host:fn(P,U),stage:fn(P,U,P,U),cancel_tx:fn(P),commit_tx:fn(P,P),
 send_one:fn(P,U,P,U,P),export_tx:fn(P,P,U),sent:fn(P),
 ingest:fn(P,P,U,P),admit:fn(P,P),receive_one:fn(P,P,U,P),
 forward_local:fn(P,P,U),settled:fn(P),read_rx:fn(P,P,U),eof_rx:fn(P),
 run_rows:fn(P,U,U,U,P,U,P,U,P,U,P)
}).symbols
export function check(r:number){if(r)throw Error("native status "+r)}
export function valid(ok:boolean){if(!ok)throw RangeError("invalid argument or state")}
const proto=Object.getPrototypeOf(Uint8Array.prototype)
const length=Object.getOwnPropertyDescriptor(proto,"length")!.get!
const backing=Object.getOwnPropertyDescriptor(proto,"buffer")!.get!
export function size(b:Uint8Array,max=65536){
 valid(b instanceof Uint8Array)
 const ab=backing.call(b),n=length.call(b)
 valid(ab instanceof ArrayBuffer&&!ab.detached&&n<=max)
 return n
}
function idOK(id:number){valid(Number.isInteger(id)&&id>0&&id<=0xffffffff)}
export class Codec {
 #header=new BigUint64Array(3)
 #d=new DataView(this.#header.buffer)
 #written=new BigUint64Array(1)
 #result=new BigUint64Array(5)
 #r=new DataView(this.#result.buffer)
 constructor(){this.#d.setUint16(16,1,true);this.#d.setUint8(18,2)}
 encode(id:number,seq:bigint,p:Uint8Array,out:Uint8Array){
  idOK(id);valid(typeof seq==="bigint"&&seq>=0n&&seq<=0xffffffffffffffffn)
  const n=size(p),cap=size(out,65560)
  this.#header[0]=seq;this.#d.setUint32(8,id,true);this.#d.setUint32(12,n,true)
  check(abi.zicomm_frame_encode(this.#header,n?p:null,n,out,cap,this.#written))
  return n+24
 }
 decode(w:Uint8Array){
  check(abi.zicomm_frame_decode(w,size(w,65560),this.#result))
  this.#result[3]=0n;return this.#result[0]
 }
 get id(){return this.#r.getUint32(8,true)}
 get kind(){return this.#r.getUint8(18)}
 get length(){return this.#r.getUint32(12,true)}
}
let life=0n
export class Native {
 #h:Pointer|null
 #m=new BigUint64Array(6)
 #seq=new BigUint64Array(1)
 #active=false
 constructor(count:number){
  valid(Number.isInteger(count)&&count>0&&count<=128)
  this.#h=z.create(count,++life)
  if(!this.#h)throw Error("init")
 }
 #live(){if(!this.#h)throw Error("disposed");return this.#h}
 prepare(id:number,p:Uint8Array){idOK(id);check(z.stage(this.#live(),id,p,size(p)))}
 cancel(){check(z.cancel_tx(this.#live()))}
 commit(){check(z.commit_tx(this.#live(),this.#seq));return this.#seq[0]}
 send(id:number,p:Uint8Array){
  idOK(id);check(z.send_one(this.#live(),id,p,size(p),this.#seq));return this.#seq[0]
 }
 wire(b:Uint8Array){check(z.export_tx(this.#live(),b,size(b,65560)))}
 sent(){check(z.sent(this.#live()))}
 feed(b:Uint8Array,fused=true){
  check((fused?z.receive_one:z.ingest)(this.#live(),b,size(b,65560),this.#m))
  this.#active=fused&&this.#m[1]===1n
  return Number(this.#m[0])
 }
 local(fused:boolean){
  check(z.forward_local(this.#live(),this.#m,+fused));this.#active=fused
 }
 accept(){check(z.admit(this.#live(),this.#m));this.#active=true}
 get active(){return this.#active}
 get id(){valid(this.#active);return Number(this.#m[2])}
 get seq(){valid(this.#active);return this.#m[3]}
 get length(){valid(this.#active);return Number(this.#m[4])}
 get kind(){valid(this.#active);return Number(this.#m[5])}
 read(b:Uint8Array){check(z.read_rx(this.#live(),b,size(b)))}
 settle(){check(z.settled(this.#live()));this.#active=false}
 finish(){check(z.eof_rx(this.#live()))}
 close(failed=false){
  const h=this.#h
  if(h){this.#h=null;this.#active=false;check(z.release_host(h,+failed))}
 }
 [Symbol.dispose](){this.close()}
 static run(s:Native|null,op:number,count:number,n:number,p:Uint8Array,w:Uint8Array,
  rows:BigUint64Array,progress:Uint32Array){
  valid(Number.isInteger(op)&&op>=0&&op<=3&&Number.isInteger(count)&&count>0&&count<=128)
  valid(Number.isInteger(n)&&n>=0&&n<=65536)
  const a=size(p,128*65536),b=size(w,128*65560)
  valid(rows instanceof BigUint64Array&&progress instanceof Uint32Array&&length.call(progress)===4)
  const words=length.call(rows)
  valid(words<=512&&words>=count*4)
  const buffers=[p,w,rows,progress].map(x=>backing.call(x))
  valid(buffers.every(x=>x instanceof ArrayBuffer&&!x.detached)&&new Set(buffers).size===4)
  return z.run_rows(s?s.#live():null,op,count,n,a?p:null,a,b?w:null,b,rows,words,progress)
 }
}

// Fixed storage, private metadata. Caller owns each wire until reusing this slot.
export class Slot {
 readonly codec=new Codec()
 readonly wire:Uint8Array
 constructor(n:number){valid(Number.isInteger(n)&&n>=0&&n<=65536);this.wire=new Uint8Array(n+24)}
}
export class Pool {
 #free:Slot[]
 #busy=new Map<Slot,number>()
 #generation=0
 constructor(n:number,count:number){
  valid(Number.isInteger(count)&&count>0&&count<=128)
  this.#free=Array.from({length:count},()=>new Slot(n))
 }
 acquire(){
  const slot=this.#free.pop()
  if(!slot)throw Error("full")
  const key=++this.#generation
  this.#busy.set(slot,key)
  return {slot,release:()=>{
   valid(this.#busy.get(slot)===key);this.#busy.delete(slot);this.#free.push(slot)
  }}
 }
}
